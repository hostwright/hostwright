import Foundation
import HostwrightCluster
import HostwrightControlPlane
import HostwrightManifest
import HostwrightReconciler
import HostwrightScheduler
import Synchronization
@testable import HostwrightDaemon
@testable import HostwrightState
import XCTest

final class DaemonClusterMixedPlacementJournalTests: XCTestCase {
    func testMixedPlacementRequiresFreshControlCapacityAndExactLocalCompletion() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-mixed-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        let workerStore = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        try store.migrate()
        try workerStore.migrate()
        let worker = try MeasuredWorkerLink(controlStore: store)
        let authority = worker.authority
        let controlNode = authority.controlNodeUUID
        let roster = ClusterNodeRepository(store: store)
        let pressureProbe = NominalWorkerPressure()
        _ = try await worker.ingestMeasurement(from: workerStore, into: roster, pressureProbe: pressureProbe)
        let identity = try XCTUnwrap(roster.localControlIdentity())
        let sampledAt = Date()
        let controlPressure = SchedulerPressureAuthorityCoordinator(
            probe: pressureProbe, repository: store.schedulerAdmissions, clock: { sampledAt })
        let controlReport = try ClusterControlCapacitySampler(store: store).measure(
            nodeID: controlNode, now: sampledAt, pressure: controlPressure)
        try roster.recordLocalControlReport(controlReport, identity: identity, now: sampledAt)

        func pin(_ node: UUID) throws -> ClusterNodeRepository.PlacementPin {
            let status = try XCTUnwrap(roster.load(nameOrUUID: node.uuidString))
            return .init(name: status.name, metadataDigest: try XCTUnwrap(status.placementMetadataDigest()),
                         report: try XCTUnwrap(status.capacity))
        }
        let controlPin = try pin(controlNode)
        let workerPin = try pin(worker.workerID)
        let workerName = try XCTUnwrap(roster.load(nameOrUUID: worker.workerID.uuidString)).name
        let project = UUID()
        let operation = UUID()
        let manifest = try ManifestValidator.validated("""
            version: 3
            project: mixed
            services:
              bound:
                image: local/bound:latest
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
                volumes:
                  - {type: bind, source: ./data, target: /data, readOnly: true}
              web:
                image: local/web:latest
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
                scheduling:
                  requiredAffinity:
                    - {key: hostwright.io/node, operator: in, values: [\(workerName)]}
            """)
        let admissions = try ManifestSchedulerAdmissionBridge.map(manifest: manifest, subjectID: "operator",
            controlHostNodeID: controlNode)
        let candidates = try ClusterLifecycleSchedulerNodes(store: store).snapshot(
            input: SchedulerEngineInput(pendingWorkloads: [], nodes: []), identity: identity,
            provider: "unreported", runtime: "unreported", now: Date(), refreshControl: false
        ).input.nodes
        let placement = try DaemonClusterLifecycleCommand.makePlacement(project: project, admissions: admissions,
            workloads: admissions.map(\.workload), candidates: candidates)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: placement.replicas.map { ($0.serviceName, $0.nodeUUID) }),
            ["bound": controlNode, "web": worker.workerID])
        let inputs = try ClusterAssignmentRecoveryInputs(
            canonicalManifest: ManifestCanonicalEncoder.encode(manifest),
            canonicalPlacementMapJSON: String(decoding: try ControlPlaneCanonicalJSON.encode(placement), as: UTF8.self)
        )
        let localOffer = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: project, generation: 1,
                                                    fencingToken: UUID(), inputs: inputs)
        let workerOffer = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: project, generation: 1,
                                                     fencingToken: UUID(), inputs: inputs)
        let offers = [controlNode: localOffer, worker.workerID: workerOffer]
        let providerDigest = String(repeating: "a", count: 64)
        let workerHash = String(repeating: "b", count: 64)
        let localPlan = try LifecyclePlan(
            command: .up, projectID: "project-mixed", projectName: "mixed", projectResourceUUID: project.uuidString.lowercased(),
            projectGeneration: 1, providerID: .appleContainerCLI, providerGeneration: 1,
            manifestSHA256: inputs.manifestSHA256, observationSHA256: providerDigest, capabilitySHA256: providerDigest,
            parallelism: 2, nodes: [], clusterScope: .init(nodeUUID: controlNode, assignmentGeneration: 1, placementMapSHA256: inputs.placementMapSHA256,
                                          fencingToken: localOffer.fencingToken, operationUUID: operation, remoteGates: [])
        )
        let links = DaemonClusterControlLinks()
        let repository = ClusterWorkerRemovalRepository(store: store)
        let dispatch = DaemonClusterWorkerLifecycleDispatch(repository: repository, links: links)
        let preview = try await worker.withSession(workerStore: workerStore, planSlice: { request, _ in
            XCTAssertEqual(request.offer, workerOffer)
            XCTAssertEqual(request.assignmentGenerations, offers.mapValues(\.generation))
            let assigned = try ClusterSupersededStopPlan.placementMap(XCTUnwrap(request.offer).inputs, project: project)
            XCTAssertEqual(assigned.replicas.filter { $0.nodeUUID == worker.workerID }.map(\.serviceName), ["web"])
            return workerHash
        }) { session, _ in
            let link = DaemonClusterControlLinks.Link(target: .init(nodeUUID: worker.workerID, address: "127.0.0.1:4431",
                serverSHA256: session.worker.certificateSHA256), authority: authority, session: session)
            try links.register(link, repository: repository)
            defer { links.discard(link) }
            do {
                _ = try await dispatch.preview(offers: offers, operationUUID: operation, command: .up, timeoutSeconds: 30, parallelism: 2)
                XCTFail("A worker-only dispatcher must refuse a mixed preview.")
            } catch DaemonClusterWorkerLifecycleDispatch.DispatchError.invalidOffers {}
            return try await dispatch.preview(offers: offers, operationUUID: operation, command: .up, timeoutSeconds: 30, parallelism: 2) {
                request, currentAuthority in
                XCTAssertEqual(currentAuthority, authority)
                XCTAssertEqual(request.targetNodeUUID, controlNode)
                XCTAssertEqual(request.offer, localOffer)
                return localPlan
            }
        }
        let local = try localOffer.confirmed(nodePlanSHA256: localPlan.planSHA256)
        let remote = try workerOffer.confirmed(nodePlanSHA256: workerHash)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: preview.commitment.nodePlans.map { ($0.nodeUUID, $0.nodePlanSHA256) }),
                       [controlNode: local.nodePlanSHA256, worker.workerID: remote.nodePlanSHA256])
        let journal = ClusterInitialUpJournal(store: store)
        let options = ClusterInitialUpJournal.Options(authority: authority, subject: "operator", timeoutSeconds: 30, parallelism: 2,
                                                     controlManifestPath: root.appendingPathComponent("hostwright.yaml").path)
        func begin(control: ClusterNodeRepository.PlacementPin) throws -> ClusterInitialUpJournal.Entry {
            try journal.begin(operation: operation, project: project, planSHA256: preview.commitment.clusterPlanSHA256,
                inputs: inputs, options: options,
                assignments: [controlNode: local, worker.workerID: remote], placementPins: [controlNode: control, worker.workerID: workerPin],
                authority: authority)
        }

        let original = try XCTUnwrap(roster.load(nameOrUUID: controlNode.uuidString)?.capacity)
        let now = Date()
        let stamp = ISO8601DateFormatter().string(from: now)
        let newer = try ClusterNodeCapacityReport(
            capacity: .init(nodeID: controlNode, capacity: original.capacity.capacity,
                            generation: original.capacity.generation + 1, observedAt: stamp),
            pressure: .init(nodeID: controlNode, posture: original.pressure.posture,
                            generation: original.pressure.generation + 1, observedAt: stamp,
                            evidenceDigest: original.pressure.evidenceDigest, policyState: original.pressure.policyState)
        )
        try roster.recordLocalControlReport(newer, identity: identity, now: now)
        XCTAssertThrowsError(try begin(control: controlPin)) {
            XCTAssertEqual($0 as? SchedulerAdmissionError, .staleInput(field: "cluster-placement"))
        }
        XCTAssertNil(try journal.load(project: project))
        let created = try begin(control: pin(controlNode))
        XCTAssertEqual(created.assignments, [controlNode: local, worker.workerID: remote])

        let reopenedStore = SQLiteStateStore(configuration: store.configuration)
        let reopened = ClusterInitialUpJournal(store: reopenedStore)
        XCTAssertEqual(try reopened.load(project: project), created)
        func complete(_ node: UUID) throws {
            try reopened.record(operation: operation, project: project, node: node, outcome: .init(status: .executed),
                                authority: authority)
        }
        XCTAssertThrowsError(try complete(controlNode)) {
            XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
        }
        let projectID = "project-mixed"
        try reopenedStore.desiredStates.registerProjectForAdmission(.init(
            id: projectID, name: "mixed", manifestPath: nil, manifestHash: inputs.manifestSHA256, createdAt: stamp, updatedAt: stamp,
            resourceUUID: project.uuidString.lowercased(), manifestVersion: 3, mutationProvider: "apple-container-cli", providerGeneration: 1
        ))
        func insertReceipt(fence: UUID) throws {
            let receipt = try OperationGroupRecord(
                id: UUID().uuidString.lowercased(), operationID: operation.uuidString.lowercased(), groupKind: "lifecycle-v1",
                projectID: projectID, serviceName: nil, plannedActionType: "up", status: .succeeded,
                groupIdempotencyKey: local.nodePlanSHA256, planHash: local.nodePlanSHA256, checkpoint: "verified",
                lockOwner: nil, lockExpiresAt: nil, rollbackAvailable: false, manualRecoveryHintRedacted: "",
                createdAt: stamp, updatedAt: stamp, metadataJSONRedacted: "{}", fencingToken: fence.uuidString.lowercased()
            )
            try reopenedStore.withValidatedConnection { try reopenedStore.operationGroups.insert(receipt, on: $0) }
        }
        try insertReceipt(fence: remote.fencingToken)
        XCTAssertThrowsError(try complete(controlNode))
        try insertReceipt(fence: local.fencingToken)
        let effects = Mutex<[UUID]>([])
        let digest = preview.commitment.clusterPlanSHA256
        let restored = try dispatch.restore(offers: offers, operationUUID: operation, timeoutSeconds: 30, parallelism: 2,
            nodePlans: preview.commitment.nodePlans, expectedClusterSHA256: digest, authority: authority, includesControl: true)
        try await worker.withSession(workerStore: workerStore, executeSlice: { request, confirmation, _, requireLiveSession in
            try requireLiveSession()
            XCTAssertEqual(request.targetNodeUUID, worker.workerID)
            XCTAssertEqual(confirmation, remote.nodePlanSHA256)
            effects.withLock { $0.append(request.targetNodeUUID) }
            return .init(status: .succeeded, operationUUID: operation, nodePlanSHA256: confirmation)
        }) { session, _ in
            let link = DaemonClusterControlLinks.Link(target: .init(nodeUUID: worker.workerID, address: "127.0.0.1:4431",
                serverSHA256: session.worker.certificateSHA256), authority: authority, session: session)
            try links.register(link, repository: repository)
            defer { links.discard(link) }
            let first = try await dispatch.execute(restored, confirmation: digest, control: .init(collect: { _, _, _ in
                XCTFail("Independent replicas need no dependency evidence.")
                throw ClusterDependencyFactError.invalidFact
            }, execute: { request, binding, _ in
                XCTAssertEqual(request.targetNodeUUID, controlNode)
                XCTAssertEqual(binding, local)
                effects.withLock { $0.append(request.targetNodeUUID) }
                return .init(status: .succeeded, operationUUID: operation, nodePlanSHA256: binding.nodePlanSHA256)
            })) { outcome in
                XCTAssertEqual(outcome.result?.status, .succeeded)
                try complete(outcome.nodeUUID)
            }
            XCTAssertEqual(first.count, 2)
            let replay = try await dispatch.execute(restored, confirmation: digest, completed: [controlNode, worker.workerID])
            XCTAssertEqual(replay.map { $0.result?.status }, [.alreadySucceeded, .alreadySucceeded])
        }
        XCTAssertEqual(effects.withLock { $0.sorted { $0.uuidString < $1.uuidString } },
                       [controlNode, worker.workerID].sorted { $0.uuidString < $1.uuidString })
        let finished = try XCTUnwrap(reopened.projectStatus(project: project, authority: authority))
        XCTAssertEqual(finished.nodes[controlNode]?.outcome, .executed)
        XCTAssertEqual(finished.nodes[worker.workerID]?.outcome, .executed)
        XCTAssertEqual(try reopenedStore.events.loadAll().filter { $0.type == "cluster.assignment.completed" }.count, 2)
    }
}
