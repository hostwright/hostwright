import CryptoKit
import Darwin
import Foundation
import HostwrightCluster
import HostwrightControlPlane
import HostwrightManifest
@testable import HostwrightNetworkHelperCore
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
            networks:
              backend: {}
            ingress:
              route:
                port: 9090
                routes:
                  - hostname: web.hostwright.internal
                    pathPrefix: /remote
                    methods: [GET]
                    targetService: web
                    targetPort: 8080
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
                ports: ["8080:8080"]
                networks: [backend]
                update: {strategy: rolling, maxSurge: 0, maxUnavailable: 1}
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
        let spread = try ManifestValidator.validated("""
            version: 3
            project: spread
            services:
              web:
                image: local/web:latest
                replicas: 2
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
                scheduling:
                  topologySpread:
                    - {topologyKey: hostwright.io/node, maxSkew: 1, whenUnsatisfiable: do-not-schedule}
            """)
        let replicas = try ManifestSchedulerAdmissionBridge.map(manifest: spread, subjectID: "operator",
            controlHostNodeID: controlNode)
        for order in [candidates, Array(candidates.reversed())] {
            let result = try DaemonClusterLifecycleCommand.makePlacement(project: UUID(), admissions: replicas,
                workloads: replicas.map(\.workload), candidates: order)
            XCTAssertEqual(Set(result.replicas.map(\.nodeUUID)), [controlNode, worker.workerID])
        }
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
        @discardableResult func insertReceipt(fence: UUID) throws -> String {
            let receipt = try OperationGroupRecord(
                id: UUID().uuidString.lowercased(), operationID: operation.uuidString.lowercased(), groupKind: "lifecycle-v1",
                projectID: projectID, serviceName: nil, plannedActionType: "up", status: .succeeded,
                groupIdempotencyKey: local.nodePlanSHA256, planHash: local.nodePlanSHA256, checkpoint: "verified",
                lockOwner: nil, lockExpiresAt: nil, rollbackAvailable: false, manualRecoveryHintRedacted: "",
                createdAt: stamp, updatedAt: stamp, metadataJSONRedacted: "{}", fencingToken: fence.uuidString.lowercased()
            )
            try reopenedStore.withValidatedConnection { try reopenedStore.operationGroups.insert(receipt, on: $0) }
            return receipt.id
        }
        try insertReceipt(fence: remote.fencingToken)
        XCTAssertThrowsError(try complete(controlNode))
        let groupID = try insertReceipt(fence: local.fencingToken)
        let effects = Mutex<[UUID]>([])
        let peerLeaf = Mutex<String?>(nil)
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
            peerLeaf.withLock { $0 = session.worker.certificateSHA256 }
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

        let controlAudit = TamperEvidentAuditTrail(store: reopenedStore, keyStore: InMemoryAuditSigningKeyStore())
        let workerAudit = TamperEvidentAuditTrail(store: workerStore, keyStore: InMemoryAuditSigningKeyStore())
        let gateway = DaemonClusterControlGateway(store: reopenedStore,
            services: .init(store: reopenedStore, links: links, auditRecorder: controlAudit))
        let dns = UUID()
        let address = "192.0.2.2"
        let scope = try NetworkHelperSocketHandoffTarget.GatewayScope(
            dnsUUID: dns, generation: 1, fencingToken: local.fencingToken, listenAddress: address)
        func handoff(assignment: UUID, port: UInt16 = 8080) throws -> NetworkHelperSocketHandoffTarget {
            try .init(projectUUID: project, assignmentUUID: assignment, nodeUUID: worker.workerID,
                      serviceName: "web", port: port, gateway: scope)
        }
        let target = try handoff(assignment: local.assignmentUUID)
        XCTAssertThrowsError(try gateway.requireRoute(target))
        let dnsID = dns.uuidString.lowercased()
        let projectUUID = project.uuidString.lowercased()
        let fence = local.fencingToken.uuidString.lowercased()
        try reopenedStore.withValidatedConnection { connection in
            try connection.run("""
                INSERT INTO network_dns_instances (id, project_uuid, generation, provider_id, provider_generation, fencing_token,
                    desired_sha256, observed_sha256, lifecycle_state, finalizer_state, last_ready_record_sha256, operation_group_id)
                VALUES (?, ?, 1, 'apple-container-cli', 1, ?, ?, ?, 'available', 'active', ?, ?)
                """, bindings: [.text(dnsID), .text(projectUUID), .text(fence), .text(digest), .text(digest), .text(digest), .text(groupID)])
            try connection.run("""
                INSERT INTO network_port_reservations (id, project_uuid, resource_uuid, service_name, generation, provider_id,
                    provider_generation, fencing_token, bind_address, host_port, container_port, protocol, allocation_kind,
                    desired_sha256, observed_sha256, lifecycle_state, finalizer_state, operation_group_id, created_at, updated_at)
                VALUES (?, ?, ?, 'fixture-gateway', 1, 'apple-container-cli', 1, ?, ?, 8080, 8080, 'tcp', 'fixed',
                    ?, ?, 'active', 'active', ?, ?, ?)
                """, bindings: [.text(UUID().uuidString.lowercased()), .text(projectUUID), .text(dnsID), .text(fence),
                    .text(address), .text(digest), .text(digest), .text(groupID), .text(stamp), .text(stamp)])
        }
        try reopenedStore.withValidatedConnection { connection in
            try connection.run("UPDATE network_port_reservations SET container_port = 8081 WHERE resource_uuid = ?",
                               bindings: [.text(dnsID)])
        }
        XCTAssertThrowsError(try gateway.requireRoute(target)) {
            XCTAssertEqual($0 as? NetworkHelperSocketHandoffError, .refused)
        }
        try reopenedStore.withValidatedConnection { connection in
            try connection.run("UPDATE network_port_reservations SET container_port = 8080 WHERE resource_uuid = ?",
                               bindings: [.text(dnsID)])
        }
        let route = try gateway.requireRoute(target)
        XCTAssertEqual(route.binding, remote)
        XCTAssertEqual(route.operation, operation)
        XCTAssertEqual(route.destinations.map { $0.placementID.uuidString.lowercased() },
                       [placement.replicas[1].placementID(projectUUID: project)])
        let page = try reopened.controlDNSProjects(after: nil)
        XCTAssertEqual(page.projects, [project])
        XCTAssertEqual(try reopened.controlDNSProjects(after: project).projects, [])
        XCTAssertThrowsError(try gateway.requireRoute(handoff(assignment: remote.assignmentUUID)))
        XCTAssertThrowsError(try gateway.requireRoute(handoff(assignment: local.assignmentUUID, port: 8081)))
        func ingress(method: String = "GET", generation: Int = 1) throws -> NetworkHelperSocketHandoffTarget {
            try .init(projectUUID: project, assignmentUUID: local.assignmentUUID, nodeUUID: worker.workerID,
                      serviceName: "web", port: 8080, socketKind: .ingressUpstream,
                      ingress: .init(dnsUUID: dns, generation: generation, fencingToken: local.fencingToken,
                                     listenerName: "route", hostname: "web.hostwright.internal", pathPrefix: "/remote",
                                     protocolName: .http, method: method, waitsForConnection: true))
        }
        let ingressTarget = try ingress()
        XCTAssertEqual(try gateway.requireRoute(ingressTarget), route)
        XCTAssertThrowsError(try gateway.requireRoute(ingress(method: "POST")))
        XCTAssertThrowsError(try gateway.requireRoute(ingress(generation: 2)))
        try await forwardThroughGateway(gateway, target: ingressTarget, route: route, worker: worker, workerStore: workerStore,
                                        links: links, repository: repository, controlAudit: controlAudit, workerAudit: workerAudit)
        try reopenedStore.withValidatedConnection { connection in
            try connection.run("UPDATE network_port_reservations SET lifecycle_state = 'released', finalizer_state = 'released' WHERE resource_uuid = ?",
                               bindings: [.text(dnsID)])
        }
        XCTAssertThrowsError(try gateway.requireRoute(target))

        let localReplica = try XCTUnwrap(placement.replicas.first(where: { $0.nodeUUID == controlNode }))
        let placementID = try XCTUnwrap(UUID(uuidString: localReplica.placementID(projectUUID: project)))
        let localTarget = try ClusterDependencyTarget(projectUUID: project, nodeUUID: controlNode, placementID: placementID,
                                                 placementEpoch: localReplica.epoch, assignmentGeneration: local.generation)
        let assignment = try reopened.requireControlAssignment(binding: local, operation: operation, authority: authority)
        let facts = ClusterDependencyFactRepository(store: reopenedStore)
        let permits = ClusterDisruptionPermitRepository(store: reopenedStore)
        let entry = try XCTUnwrap(reopened.load(project: project))
        let observedAt = Date()
        let resource = UUID()
        let live = try facts.recordControlUp(target: localTarget, state: .ready, resourceUUID: resource,
            assignment: assignment, observedAt: observedAt, now: observedAt, authority: authority)
        func measured(_ fact: ClusterDependencyFact, leaf: String? = nil) throws -> [UUID: ClusterDependencyFact] {
            let observation = ClusterDisruptionObservation(fact: fact, assignment: local, serverSHA256: leaf,
                receivedAtMilliseconds: live.observedAtMilliseconds)
            return try permits.withScope(entry, authority: authority, now: Date(), readOnly: true) { scope, stamp, connection in
                try permits.measureBudget([observation], scope: scope, authority: authority, timestamp: stamp, on: connection)
            }
        }
        XCTAssertEqual(try measured(live), [placementID: live])
        XCTAssertThrowsError(try measured(live, leaf: String(repeating: "f", count: 64))) {
            XCTAssertEqual($0 as? ClusterDisruptionPermitError, .invalidObservation)
        }
        let forged = ClusterDependencyFact(clusterOperationUUID: operation, target: localTarget, sequence: live.sequence, state: .ready,
                                           observedAtMilliseconds: live.observedAtMilliseconds, resourceUUID: UUID(), restartVerified: nil)
        XCTAssertThrowsError(try measured(forged)) {
            XCTAssertEqual($0 as? ClusterDisruptionPermitError, .invalidObservation)
        }
        let lost = try facts.recordControlUp(target: localTarget, state: .unavailable, resourceUUID: nil,
            assignment: assignment, observedAt: observedAt, now: observedAt, authority: authority)
        XCTAssertEqual(try measured(lost), [placementID: lost])
        XCTAssertThrowsError(try measured(live)) {
            XCTAssertEqual($0 as? ClusterDisruptionPermitError, .invalidObservation)
        }

        let workerReplica = try XCTUnwrap(placement.replicas.first(where: { $0.nodeUUID == worker.workerID }))
        let workerPlacement = try XCTUnwrap(UUID(uuidString: workerReplica.placementID(projectUUID: project)))
        let workerTarget = try ClusterDependencyTarget(projectUUID: project, nodeUUID: worker.workerID, placementID: workerPlacement,
                                                       placementEpoch: workerReplica.epoch, assignmentGeneration: remote.generation)
        let workerFact = ClusterDependencyFact(clusterOperationUUID: operation, target: workerTarget, sequence: 1, state: .ready,
            observedAtMilliseconds: live.observedAtMilliseconds, resourceUUID: UUID(), restartVerified: nil)
        let workerObservation = ClusterDisruptionObservation(fact: workerFact, assignment: remote,
            serverSHA256: try XCTUnwrap(peerLeaf.withLock { $0 }), receivedAtMilliseconds: live.observedAtMilliseconds)
        let permit = try permits.reserve(id: UUID(), target: workerTarget, operation: entry, authority: authority,
                                         observations: [workerObservation], now: Date())
        func readLocal(forBudget: Bool) throws -> ClusterAcceptedAssignment {
            try reopened.requireControlAssignment(binding: local, operation: operation, authority: authority,
                                                   forRolloutBudget: forBudget)
        }
        XCTAssertThrowsError(try readLocal(forBudget: true))
        _ = try permits.dispatch(permit, operation: entry, authority: authority, replacing: XCTUnwrap(workerFact.resourceUUID),
                                 with: UUID(), observations: [workerObservation], now: Date())
        XCTAssertThrowsError(try readLocal(forBudget: false))
        XCTAssertEqual(try readLocal(forBudget: true), assignment)
        let refreshedAt = Date()
        let refreshed = try facts.recordControlUp(target: localTarget, state: .ready, resourceUUID: resource, assignment: assignment,
            observedAt: refreshedAt, now: refreshedAt, authority: authority, forRolloutBudget: true)
        XCTAssertGreaterThan(refreshed.sequence, lost.sequence)
    }

    private func forwardThroughGateway(
        _ gateway: DaemonClusterControlGateway, target: NetworkHelperSocketHandoffTarget, route: DaemonClusterControlGateway.Route,
        worker: MeasuredWorkerLink, workerStore: SQLiteStateStore,
        links: DaemonClusterControlLinks, repository: ClusterWorkerRemovalRepository,
        controlAudit: TamperEvidentAuditTrail, workerAudit: TamperEvidentAuditTrail
    ) async throws {
        let endpoint = try LoopbackService()
        let banner = Data([0xff, 0x10, 0x00])
        let payload = Data([0x40, 0x00, 0xb2, 0x18])
        let expectedDestination = try XCTUnwrap(route.destinations.first)
        let server = Task { try await endpoint.serve(banner: banner, expected: payload) }
        defer { server.cancel() }
        let requests = Mutex<[ClusterWorkerServiceStreamRequest]>([])
        let admit = Mutex(false)
        try await worker.withSession(workerStore: workerStore, serviceStream: { request, handoff, requireLive in
            try requireLive()
            XCTAssertEqual(handoff.nodeID, ClusterNodeID(uuid: route.source))
            XCTAssertEqual(request.sourceNodeUUID, route.source)
            XCTAssertEqual(request.target.operationUUID, route.operation)
            XCTAssertEqual(request.target.binding, route.binding)
            XCTAssertEqual(request.target.targets, [expectedDestination])
            XCTAssertEqual(request.port, target.port)
            XCTAssertEqual(request.serviceName, target.serviceName)
            requests.withLock { $0.append(request) }
            guard admit.withLock({ $0 }) else { throw ClusterEnrolledLinkError.unauthorizedPeer }
            let tcp = try await DaemonClusterServiceSocket.connect(to: "127.0.0.1", port: endpoint.port, deadline: .now + .seconds(3))
            return { stream in try await tcp.forward(stream: stream, revalidate: { try requireLive() }) }
        }, workerExecutionAudit: workerAudit) { session, timeout in
            let link = DaemonClusterControlLinks.Link(target: .init(nodeUUID: worker.workerID, address: "127.0.0.1:4431",
                serverSHA256: session.worker.certificateSHA256), authority: worker.authority, session: session)
            try links.register(link, repository: repository)
            defer { links.discard(link) }
            let authorize: @Sendable () throws -> Void = {
                guard try gateway.requireRoute(target) == route else { throw NetworkHelperSocketHandoffError.refused }
            }
            do {
                let refused = try await route.open(serviceName: target.serviceName, port: target.port, client: gateway.services,
                    timeout: timeout, authorize: authorize)
                refused.cancel()
                XCTFail("Expected the worker to refuse the route before returning an open receipt.")
            } catch {
                XCTAssertEqual(requests.withLock { $0.count }, 1)
            }
            admit.withLock { $0 = true }

            var sockets = [Int32](repeating: -1, count: 2)
            guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0 else { throw POSIXError(.EIO) }
            let client = sockets[0]
            let accepted = NetworkHelperReceivedSocket(target: target, descriptor: sockets[1])
            defer { Darwin.close(client) }
            var noSignal: Int32 = 1
            var receiveTimeout = timeval(tv_sec: 5, tv_usec: 0)
            guard setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0,
                  setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &receiveTimeout, socklen_t(MemoryLayout<timeval>.size)) == 0 else {
                throw POSIXError(.EIO)
            }
            let forwarding = Task { try await gateway.forward(accepted) }
            defer { forwarding.cancel() }
            try NetworkHelperSocketHandoff.waitForIngressConnection(
                on: client, by: NetworkHelperConnectionHandler.monotonicMilliseconds() + 5_000
            )
            XCTAssertEqual(try receive(banner.count, from: client), banner)
            let written = payload.withUnsafeBytes { Darwin.send(client, $0.baseAddress, $0.count, 0) }
            XCTAssertEqual(written, payload.count)
            XCTAssertEqual(Darwin.shutdown(client, SHUT_WR), 0)
            XCTAssertEqual(try receive(payload.count, from: client), payload)
            XCTAssertEqual(try receive(1, from: client), Data())
            try await forwarding.value
        }
        try await server.value
        try assertGatewayAudit(requests.withLock { $0 }, control: controlAudit, worker: workerAudit)
    }

    private func assertGatewayAudit(
        _ requests: [ClusterWorkerServiceStreamRequest], control: TamperEvidentAuditTrail, worker: TamperEvidentAuditTrail
    ) throws {
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(Set(requests.map { $0.target.requestUUID }).count, 2)
        for (trail, outcomes) in [(control, ["issued", "unconfirmed", "issued", "opened"]),
                                   (worker, ["accepted", "unconfirmed", "accepted", "opened"])] {
            let bytes = try trail.exportVerified()
            XCTAssertEqual(try TamperEvidentAuditTrail.verifyExport(bytes).health, .healthy)
            let records = try JSONDecoder().decode(AuditExportBundle.self, from: bytes).records.map(\.record)
                .filter { $0.reasonCode.hasPrefix("cluster.link.service-open.") }
            XCTAssertEqual(records.map(\.outcome), outcomes)
            for (index, request) in requests.enumerated() {
                let digest = try SHA256.hash(data: ControlPlaneCanonicalJSON.encode(request)).map { String(format: "%02x", $0) }.joined()
                for record in records.dropFirst(2 * index).prefix(2) {
                    XCTAssertEqual(record.operationRef, request.target.operationUUID.uuidString.lowercased())
                    XCTAssertEqual(record.requestID, request.target.requestUUID.uuidString.lowercased())
                    XCTAssertEqual(record.target, "cluster.node.\(request.target.targetNodeUUID.uuidString.lowercased())")
                    XCTAssertEqual(record.payloadDigest, "sha256:\(digest)")
                }
            }
        }
    }

    private func receive(_ count: Int, from socket: Int32) throws -> Data {
        var received = Data()
        var bytes = [UInt8](repeating: 0, count: count)
        while received.count < count {
            let remaining = count - received.count
            let read = bytes.withUnsafeMutableBytes { Darwin.recv(socket, $0.baseAddress, remaining, 0) }
            if read == 0 { break }
            if read < 0 && errno == EINTR { continue }
            guard read > 0 else { throw POSIXError(.EIO) }
            received.append(contentsOf: bytes.prefix(read))
        }
        return received
    }
}
