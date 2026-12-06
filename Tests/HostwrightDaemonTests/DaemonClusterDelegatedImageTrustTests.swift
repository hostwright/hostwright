import Foundation
import HostwrightCluster
import HostwrightControlPlane
import HostwrightManifest
import HostwrightReconciler
import HostwrightRegistry
import HostwrightState
import XCTest
@testable import HostwrightDaemon

final class DaemonClusterDelegatedImageTrustTests: XCTestCase {
    func testReopenedDrainDeliversOriginalDelegationOverTheEnrolledLink() async throws {
        try await verifyDelegatedDrain(retainsSource: false)
    }

    func testPartialDrainRetainsVerifiedSourceAndDelegatesOnlyToTheDestination() async throws {
        try await verifyDelegatedDrain(retainsSource: true)
    }

    private func verifyDelegatedDrain(retainsSource: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-delegated-image-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let controlStore = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        let workerStore = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        let sourceStore = SQLiteStateStore(path: root.appendingPathComponent("source.sqlite").path)
        for store in [controlStore, workerStore, sourceStore] { try store.migrate() }
        let workers = try MeasuredWorkerLink.makeWorkers(controlStore: controlStore, count: 2)
        let source = workers[0]
        let worker = workers[1]
        let node = worker.workerID
        let control = worker.authority.controlNodeUUID
        let project = UUID()
        let operation = UUID()
        let digest = "sha256:" + String(repeating: "a", count: 64)
        let nodePlan = String(repeating: "c", count: 64)
        let missingKey = root.appendingPathComponent("absent-control-key.pub").path
        let manifest = try ManifestValidator.validated("""
            version: 3
            project: gateway
            imagePolicy: require-digest
            imageTrust:
              threshold: 1
              authorities:
                - id: release
                  type: keyed
                  publicKey: \(missingKey)
            services:
              api:
                image: registry.example/app@\(digest)
                replicas: \(retainsSource ? 2 : 1)
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
            """)
        func recoveryInputs(node: UUID, epoch: Int64) throws -> ClusterAssignmentRecoveryInputs {
            var replicas: [ClusterReplicaPlacement] = [
                .init(serviceName: "api", replicaIndex: 0, nodeUUID: node, epoch: epoch)
            ]
            if retainsSource { replicas.append(.init(serviceName: "api", replicaIndex: 1, nodeUUID: source.workerID, epoch: 1)) }
            let placement = ClusterPlacementMap(projectUUID: project, replicas: replicas)
            return try ClusterAssignmentRecoveryInputs(
                canonicalManifest: ManifestCanonicalEncoder.encode(manifest),
                canonicalPlacementMapJSON: String(decoding: ControlPlaneCanonicalJSON.encode(placement), as: UTF8.self)
            )
        }
        let inputs = try recoveryInputs(node: node, epoch: 2)
        let offer = try ClusterAssignmentOffer(
            assignmentUUID: UUID(), projectUUID: project, generation: 1, fencingToken: UUID(), inputs: inputs
        )
        let policy = try ManifestImageTrustPolicy.make(from: XCTUnwrap(manifest.imageTrust))
        let material = try ImageTrustPolicyMaterial.binding(
            policy: policy, trustedRootSHA256: nil, authorityMaterialSHA256: ["release": String(repeating: "b", count: 64)]
        )
        let verification = ImageTrustVerificationRecord(
            projectID: "project-gateway", serviceName: "api", descriptorDigest: digest, policySHA256: material.policySHA256,
            evidenceGraphSHA256: String(repeating: "a", count: 64), evidenceDiscoveryID: "discovery",
            trustedRootSHA256: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
            verifierVersion: "v1", matchedAuthorityIDs: ["release"], threshold: 1, outcome: "passed",
            operationGroupID: UUID().uuidString.lowercased(), createdAt: ISO8601DateFormatter().string(from: Date())
        )
        func delegation(operation: UUID) -> ClusterDelegatedImageTrustBundle {
            ClusterDelegatedImageTrustBundle(policySHA256: material.policySHA256, records: [
                .init(offer: offer, nodeUUID: node, controlNodeUUID: control, clusterOperationUUID: operation,
                      verification: verification, material: material)
            ])
        }
        let bundle = delegation(operation: operation)
        let links = DaemonClusterControlLinks()
        let repository = ClusterWorkerRemovalRepository(store: controlStore)
        let dispatch = DaemonClusterWorkerLifecycleDispatch(repository: repository, links: links, imageTrustStore: controlStore)
        var plans = [try ClusterNodePlanReference(nodeUUID: node, assignmentGeneration: 1, nodePlanSHA256: nodePlan)]
        if retainsSource { plans.append(try .init(nodeUUID: source.workerID, assignmentGeneration: 2, nodePlanSHA256: nodePlan)) }
        let commitment = try ClusterPlanCommitment(nodePlans: plans)
        let roster = ClusterNodeRepository(store: controlStore)
        func measuredPin(_ worker: MeasuredWorkerLink, store: SQLiteStateStore) async throws
            -> (ClusterNodeRepository.PlacementPin, String)
        {
            try await worker.withSession(workerStore: store) { session, timeout in
                let report = try await session.readCompatibleCapacity(timeout: timeout)
                let leaf = session.worker.certificateSHA256
                try roster.recordWorkerReport(report, authenticatedWorker: .init(
                    clusterUUID: worker.authority.clusterUUID, nodeUUID: worker.workerID,
                    certificateGeneration: worker.authority.authorityGeneration,
                    authoritySHA256: session.worker.authorityCertificateSHA256, presentedLeaf: .server(leaf)
                ), authority: worker.authority)
                let record = try XCTUnwrap(roster.load(nameOrUUID: worker.workerID.uuidString))
                return (.init(name: record.name, metadataDigest: try XCTUnwrap(record.placementMetadataDigest()), report: report), leaf)
            }
        }
        let (sourcePin, sourceLeaf) = try await measuredPin(source, store: sourceStore)
        let (destinationPin, destinationLeaf) = try await measuredPin(worker, store: workerStore)
        let journal = ClusterInitialUpJournal(store: controlStore)
        let owner = "drain-operator"
        let stamp = ISO8601DateFormatter().string(from: Date())
        try controlStore.controlIdentities.bootstrap(.init(
            subjectID: owner, userID: 501,
            codeIdentity: .init(teamIdentifier: "TESTTEAM01", signingIdentifier: "hostwright-drain-trust-fixture",
                                codeDirectoryHash: String(repeating: "a", count: 40), validationMode: .installedRequirement),
            declaredBySubjectID: owner, declaredAt: stamp, updatedAt: stamp
        ))
        let originalOperator = ClusterInitialUpJournal.DrainOperator(subject: owner, generation: 1)
        let nextOperator = ClusterInitialUpJournal.DrainOperator(subject: owner, generation: 2)
        let priorOperation = UUID()
        let priorInputs = try recoveryInputs(node: source.workerID, epoch: 1)
        let priorOffer = try ClusterAssignmentOffer(
            assignmentUUID: UUID(), projectUUID: project, generation: 1, fencingToken: UUID(), inputs: priorInputs
        )
        _ = try journal.begin(
            operation: priorOperation, project: project, planSHA256: nodePlan, inputs: priorInputs,
            options: .init(authority: worker.authority, subject: owner, timeoutSeconds: 30, parallelism: 1),
            assignments: [source.workerID: try priorOffer.confirmed(nodePlanSHA256: nodePlan)],
            placementPins: [source.workerID: sourcePin], authority: worker.authority
        )
        try journal.record(operation: priorOperation, project: project, node: source.workerID,
                           outcome: .init(status: .executed, result: "succeeded"), authority: worker.authority)
        try roster.metadata.setCordoned(true, to: source.workerID)
        let previous = try XCTUnwrap(journal.load(project: project))
        let stopOffer = try ClusterAssignmentOffer(
            assignmentUUID: UUID(), projectUUID: project, generation: 2, fencingToken: UUID(), inputs: inputs
        )
        let reservation = try ClusterInitialUpJournal.DrainReservation(
            confirmation: String(repeating: "d", count: 64), destinationPlanSHA256: commitment.clusterPlanSHA256,
            previousOperation: priorOperation, source: source.workerID, sourceOperation: retainsSource ? operation : UUID(),
            sourceBinding: stopOffer.confirmed(nodePlanSHA256: nodePlan), sourceServerSHA256: sourceLeaf,
            destinationOperation: operation,
            destinations: [.init(node: node, binding: offer.confirmed(nodePlanSHA256: nodePlan),
                                 serverSHA256: destinationLeaf, pin: destinationPin)]
        )
        let nodeKey = node.uuidString.lowercased()
        XCTAssertThrowsError(try journal.reserveDrain(reservation, inputs: inputs, previous: previous,
            authority: worker.authority, operatorIdentity: originalOperator)) {
            XCTAssertEqual($0 as? ClusterDelegatedImageTrustError, .insufficientEvidence)
        }
        XCTAssertThrowsError(try journal.reserveDrain(
            reservation, inputs: inputs, previous: previous, delegatedImageTrust: [nodeKey: delegation(operation: UUID())],
            authority: worker.authority, operatorIdentity: originalOperator
        )) {
            XCTAssertEqual($0 as? ClusterDelegatedImageTrustError, .bindingMismatch)
        }
        XCTAssertThrowsError(try journal.reserveDrain(reservation, inputs: inputs, previous: previous,
            delegatedImageTrust: [nodeKey: bundle], authority: worker.authority, operatorIdentity: nextOperator)) {
            XCTAssertEqual($0 as? ClusterAssignmentStateError, .invalidAuthority)
        }
        XCTAssertNil(try journal.loadDrain(project: project, confirmation: reservation.confirmation, authority: worker.authority))
        let saved = try journal.reserveDrain(
            reservation, inputs: inputs, previous: previous, delegatedImageTrust: [nodeKey: bundle],
            authority: worker.authority, operatorIdentity: originalOperator
        )
        let reopened = ClusterInitialUpJournal(store: SQLiteStateStore(configuration: controlStore.configuration))
        let recovered = try XCTUnwrap(reopened.loadDrain(project: project, confirmation: reservation.confirmation, authority: worker.authority))
        XCTAssertEqual(recovered, saved)
        XCTAssertEqual(recovered.delegatedImageTrust, [nodeKey: bundle])
        try recovered.requireDestinationTrust(authority: worker.authority)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missingKey))
        _ = try controlStore.controlIdentities.rotateInstalledCodeIdentity(
            subjectID: owner, expectedGeneration: 1,
            replacement: .init(teamIdentifier: "TESTTEAM01", signingIdentifier: "hostwright-drain-trust-fixture",
                               codeDirectoryHash: String(repeating: "b", count: 40), validationMode: .installedRequirement),
            updatedAt: ISO8601DateFormatter().string(from: Date())
        )
        XCTAssertThrowsError(try reopened.recordDrainSourceStop(recovered, operation: reservation.sourceOperation, planSHA256: nodePlan,
            serverSHA256: sourceLeaf, authority: worker.authority, operatorIdentity: originalOperator)) {
            XCTAssertEqual($0 as? ClusterAssignmentStateError, .invalidAuthority)
        }
        XCTAssertEqual(try reopened.loadDrain(project: project, confirmation: reservation.confirmation, authority: worker.authority), recovered)
        try reopened.recordDrainSourceStop(recovered, operation: reservation.sourceOperation, planSHA256: nodePlan,
            serverSHA256: sourceLeaf, authority: worker.authority, operatorIdentity: nextOperator)
        let ready = try XCTUnwrap(reopened.loadDrain(project: project, confirmation: reservation.confirmation, authority: worker.authority))
        XCTAssertTrue(ready.sourceStopped)
        let retained: Set<UUID> = retainsSource ? [source.workerID] : []
        var offers = [node: offer]
        if retainsSource { offers[source.workerID] = stopOffer }
        let preview = try dispatch.restore(
            offers: offers, operationUUID: operation, timeoutSeconds: 30, parallelism: 1,
            nodePlans: commitment.nodePlans, expectedClusterSHA256: commitment.clusterPlanSHA256, authority: worker.authority,
            delegatedImageTrust: ready.delegatedImageTrust, externallyVerified: retained
        )
        if retainsSource {
            do {
                _ = try await dispatch.execute(preview, confirmation: commitment.clusterPlanSHA256)
                XCTFail("A retained source must already have a verified stop receipt before destination dispatch.")
            } catch DaemonClusterWorkerLifecycleDispatch.DispatchError.invalidOffers {}
        }
        try await worker.withSession(workerStore: workerStore, executeSlice: { request, confirmation, handoff, requireLive in
            try requireLive()
            XCTAssertEqual(handoff.nodeID, ClusterNodeID(uuid: control))
            XCTAssertEqual(request.offer, offer)
            XCTAssertEqual(request.imageTrust, bundle)
            XCTAssertEqual(request.operationUUID, operation)
            XCTAssertEqual(confirmation, nodePlan)
            return .init(status: .succeeded, operationUUID: operation, nodePlanSHA256: confirmation)
        }) { session, _ in
            try links.register(.init(
                target: .init(nodeUUID: node, address: "127.0.0.1:4431", serverSHA256: session.worker.certificateSHA256),
                authority: worker.authority, session: session
            ), repository: repository)
            let outcomes = try await dispatch.execute(preview, confirmation: commitment.clusterPlanSHA256, completed: retained)
            XCTAssertEqual(outcomes.first(where: { $0.nodeUUID == node })?.result?.status, .succeeded)
            if retainsSource { XCTAssertEqual(outcomes.first(where: { $0.nodeUUID == source.workerID })?.result?.status, .alreadySucceeded) }
        }
        XCTAssertThrowsError(try reopened.recordDrainDestination(recovered, node: node, operation: operation, planSHA256: nodePlan,
            serverSHA256: destinationLeaf, authority: worker.authority, operatorIdentity: originalOperator)) {
            XCTAssertEqual($0 as? ClusterAssignmentStateError, .invalidAuthority)
        }
        XCTAssertEqual(try reopened.load(project: project), previous)
        try reopened.recordDrainDestination(recovered, node: node, operation: operation, planSHA256: nodePlan,
            serverSHA256: destinationLeaf, authority: worker.authority, operatorIdentity: nextOperator)
        let active = try XCTUnwrap(reopened.load(project: project))
        XCTAssertEqual(active.operationUUID, operation)
        XCTAssertEqual(active.assignments[source.workerID], retainsSource ? reservation.sourceBinding : nil)
    }
}
