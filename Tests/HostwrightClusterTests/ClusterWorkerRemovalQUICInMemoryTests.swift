import Foundation
import Network
@preconcurrency import Security
import Synchronization
import XCTest
import X509

@testable import HostwrightCluster
import HostwrightControlPlane
import HostwrightObservability
@testable import HostwrightState

final class ClusterWorkerRemovalQUICInMemoryTests: XCTestCase {
    func testTracedRunProofAcknowledgementBindsTheRemovalOperation() throws {
        let bytes = Data([1, 2, 3])
        let removal = UUID()
        let other = UUID()
        let legacy = ClusterWorkerRemovalWire.runProofAcknowledgement(bytes, removal: removal, traced: false)
        let traced = ClusterWorkerRemovalWire.runProofAcknowledgement(bytes, removal: removal, traced: true)
        XCTAssertEqual(legacy.count, 32)
        XCTAssertEqual(traced.count, 48)
        XCTAssertEqual(Data(traced.prefix(16)), withUnsafeBytes(of: removal.uuid) { Data($0) })
        XCTAssertEqual(Data(traced.suffix(32)), legacy)
        XCTAssertNotEqual(traced, ClusterWorkerRemovalWire.runProofAcknowledgement(bytes, removal: other, traced: true))
        let selector = ClusterOperationSelector.runRemovalProof
        XCTAssertThrowsError(try selector.requireOperation(removal, in: selector.traced(for: other))) {
            XCTAssertEqual($0 as? ClusterEnrolledLinkError, .unauthorizedPeer)
        }
    }

    func testOfflineResetReplaysTheSameReceiptAfterCredentialDeletionAndRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "hostwright-offline-reset-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try WorkerRemovalLoopbackFixture(root: root)
        let repository = ClusterWorkerResetRepository(store: fixture.workerStore)
        let original = ClusterWorkerReset(store: fixture.workerStore)
        let confirmation = try original.preview().sha256()
        let unexpectedRuntime: ClusterWorkerReset.RuntimeResolver = { _ in
            throw WorkerRemovalLoopbackFixture.Failure.unexpectedRequest
        }

        do {
            _ = try await original.confirmOffline(planSHA256: String(repeating: "0", count: 64), runtime: unexpectedRuntime)
            XCTFail("An incorrect confirmation staged the reset")
        } catch ClusterWorkerResetError.confirmationMismatch {}
        XCTAssertNil(try repository.status())

        let pending = try repository.stageOffline(confirmation: confirmation)
        let owner = try XCTUnwrap(repository.credentialOwners(for: pending).first)
        // Exercise the crash boundary after credential deletion has been durably recorded.
        try repository.recordCredentialRemoval(owner, reset: pending)
        XCTAssertTrue(try repository.credentialOwners(for: pending).isEmpty)

        let reopened = SQLiteStateStore(configuration: fixture.workerStore.configuration)
        let reset = ClusterWorkerReset(store: reopened)
        let completed = try await reset.confirmOffline(planSHA256: confirmation, runtime: unexpectedRuntime)
        XCTAssertTrue(completed.completed)
        XCTAssertEqual(completed.id, pending.id)
        XCTAssertEqual(completed.nodeUUID, fixture.workerUUID)
        XCTAssertEqual(completed.planSHA256, confirmation)
        XCTAssertNil(completed.removalProofSHA256)
        let repeated = try await reset.confirmOffline(planSHA256: confirmation, runtime: unexpectedRuntime)
        XCTAssertEqual(repeated, completed)
        XCTAssertThrowsError(try reset.preview()) { XCTAssertEqual($0 as? ClusterWorkerResetError, .workerRequired) }
        let events = try reopened.events.loadAll().filter { $0.type == "cluster.node.reset" }
        XCTAssertEqual(events.count, 1)
    }

    func testLocalConfirmationResumesRemotelyStagedResetAfterLostAcknowledgement() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hostwright-remote-reset-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try WorkerRemovalLoopbackFixture(root: root)
        let removals = ClusterWorkerRemovalRepository(store: fixture.controlStore)
        let authority = try XCTUnwrap(removals.controlAuthority())
        let intent = try removals.revokeWorker(fixture.workerUUID, authority: authority, operationUUID: UUID())
        let payload = try ControlPlaneCanonicalJSON.encode(intent)
        let repository = ClusterWorkerResetRepository(store: fixture.workerStore)
        let unexpectedRuntime: ClusterWorkerReset.RuntimeResolver = { _ in
            throw WorkerRemovalLoopbackFixture.Failure.unexpectedRequest
        }
        let removal = ClusterWorkerRemovalHandler(reset: ClusterWorkerReset(store: fixture.workerStore), runtime: unexpectedRuntime)
        let pending = try await fixture.withPeers(server: fixture.originalServer) { control, worker in
            async let serving: Void = ClusterEnrolledHeartbeat.serve(
                on: worker, timeout: fixture.timeout, authorityForEpoch: { try fixture.authority(for: worker, epoch: $0) },
                sample: { throw WorkerRemovalLoopbackFixture.Failure.unexpectedRequest }, removal: removal
            )
            try await ClusterEnrolledLinkHandshake.authenticateEnrolledSession(
                on: control, identity: fixture.client.localIdentity, membershipEpoch: fixture.epoch,
                purpose: .removal, timeout: fixture.timeout
            )
            let opened = try await control.openOperationStream(.workerRemoval, operation: intent.id, priority: .control, authorize: {})
            let stream = opened.stream
            defer { stream.cancel() }
            try await stream.sendFrame(payload, maximumPayloadBytes: 4_096)
            try await stream.finishSending()
            let staged = try await withQUICTimeout(fixture.timeout) {
                while true {
                    if let staged = try repository.status() { return staged }
                    try await Task.sleep(for: .milliseconds(25))
                }
            }
            // The controller drops the connection without consuming the acknowledgement.
            control.cancel()
            worker.cancel()
            try await serving
            return staged
        }
        XCTAssertFalse(pending.completed)
        XCTAssertEqual(pending.id, intent.id)
        XCTAssertEqual(pending.removalProofSHA256, ClusterEnrollmentToken.digest(payload))
        let removed = try fixture.controlStore.events.loadAll().filter { $0.type == ClusterEventKind.nodeRemoved.rawValue }
        let removalEvent = try XCTUnwrap(ClusterEventPayload.decode(try XCTUnwrap(removed.first)))
        XCTAssertEqual(removed.count, 1)
        XCTAssertEqual(removalEvent.clusterOperationUUID, intent.id)
        XCTAssertEqual(removalEvent.nodeUUID, intent.workerUUID)
        XCTAssertFalse(try fixture.workerStore.events.loadAll().contains { $0.type == ClusterEventKind.nodeReset.rawValue })
        let confirmation = try repository.preview().sha256()
        XCTAssertEqual(confirmation, pending.planSHA256)
        let wrongSHA = String(repeating: confirmation.first == "0" ? "1" : "0", count: 64)
        var altered = try XCTUnwrap(JSONSerialization.jsonObject(with: payload) as? [String: Any])
        altered["revokedAtMilliseconds"] = intent.revokedAtMilliseconds + 1
        let changedIntent = try JSONDecoder().decode(
            ClusterWorkerRemovalIntent.self, from: JSONSerialization.data(withJSONObject: altered)
        )
        XCTAssertThrowsError(try repository.stageRemoval(changedIntent)) {
            XCTAssertEqual($0 as? ClusterWorkerResetError, .confirmationMismatch)
        }
        XCTAssertThrowsError(try repository.stageOffline(confirmation: wrongSHA)) {
            XCTAssertEqual($0 as? ClusterWorkerResetError, .confirmationMismatch)
        }
        XCTAssertEqual(try repository.status(), pending)

        // The test leaves no persistent credentials or runtime targets for the resumed reset.
        let owner = try XCTUnwrap(repository.credentialOwners(for: pending).first)
        try repository.recordCredentialRemoval(owner, reset: pending)
        XCTAssertTrue(try repository.credentialOwners(for: pending).isEmpty)
        let reopened = SQLiteStateStore(configuration: fixture.workerStore.configuration)
        let reset = ClusterWorkerReset(store: reopened)
        let completed = try await reset.confirmOffline(planSHA256: confirmation, runtime: unexpectedRuntime)
        XCTAssertTrue(completed.completed)
        XCTAssertEqual(completed.id, pending.id)
        XCTAssertEqual(completed.removalProofSHA256, pending.removalProofSHA256)
        XCTAssertEqual(completed.planSHA256, confirmation)
        XCTAssertThrowsError(try ClusterWorkerMembershipRepository(store: reopened).workerCredential())

        let reopenedState = ClusterWorkerResetRepository(store: reopened)
        XCTAssertThrowsError(try reopenedState.stageOffline(confirmation: wrongSHA)) {
            XCTAssertEqual($0 as? ClusterWorkerResetError, .confirmationMismatch)
        }
        XCTAssertThrowsError(try reopenedState.stageRemoval(changedIntent)) {
            XCTAssertEqual($0 as? ClusterWorkerResetError, .confirmationMismatch)
        }
        let finalReset = ClusterWorkerReset(store: SQLiteStateStore(configuration: reopened.configuration))
        let replay = try await finalReset.confirmOffline(planSHA256: confirmation, runtime: unexpectedRuntime)
        XCTAssertEqual(replay, completed)
        XCTAssertEqual(try reopenedState.stageRemoval(intent), completed)
        let resetEvents = try reopened.events.loadAll().filter { $0.type == ClusterEventKind.nodeReset.rawValue }
        let resetEvent = try XCTUnwrap(ClusterEventPayload.decode(try XCTUnwrap(resetEvents.first)))
        XCTAssertEqual(resetEvents.count, 1)
        XCTAssertEqual(resetEvent.clusterOperationUUID, removalEvent.clusterOperationUUID)
        XCTAssertEqual(resetEvent.nodeUUID, removalEvent.nodeUUID)
    }

    func testRunRemovalProofDecodesRequestsAndReceiptsLargerThanOrdinaryRemoval() throws {
        let digest = String(repeating: "a", count: 64)
        let intent = ClusterWorkerRemovalIntent(
            id: UUID(), clusterUUID: UUID(), controlNodeUUID: UUID(), workerUUID: UUID(),
            authorityGeneration: 1, authoritySHA256: digest, previousEpoch: 1, revokedEpoch: 2,
            revokedAtMilliseconds: 1, activeLeaves: nil, rotation: nil
        )
        let project = UUID()
        let references = (0..<32).map { _ in
            ClusterRunRemovalProof.Reference(projectUUID: project, operationUUID: UUID(), confirmationSHA256: digest)
        }.sorted { $0.operationUUID.uuidString < $1.operationUUID.uuidString }
        let requestBytes = try ControlPlaneCanonicalJSON.encode(ClusterWorkerRemovalWire.RunProofRequest(intent: intent, references: references))
        let receipt = ClusterWorkerRunJournal.Receipt(exit: nil, absenceSHA256: digest, finishedAtMilliseconds: 1)
        let proof = try ClusterRunRemovalProof(removal: intent, runs: references.map { .init(reference: $0, receipt: receipt) })
        let proofBytes = try ControlPlaneCanonicalJSON.encode(proof)

        XCTAssertGreaterThan(requestBytes.count, 4_096)
        XCTAssertGreaterThan(proofBytes.count, 4_096)
        let decodedRequest = try ClusterWorkerRemovalWire.decodeRunProofRequest(requestBytes)
        XCTAssertEqual(decodedRequest.intent, intent)
        XCTAssertEqual(decodedRequest.references, references)
        let decodedProof = try ClusterWorkerRemovalWire.decodeRunProof(proofBytes)
        XCTAssertEqual(decodedProof, proof)
        try decodedProof.requireRemoval(decodedRequest.intent)
        try decodedProof.requireRequestedRuns(decodedRequest.references)
        ClusterListenerDecoderHarness.evaluateWire(requestBytes)
        ClusterListenerDecoderHarness.evaluateWire(proofBytes)
    }

    func testRunRemovalProofReplaysAfterLostAcknowledgementOnCleanupOnlyReconnect() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hostwright-removal-proof-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try WorkerRemovalLoopbackFixture(root: root)
        let removals = ClusterWorkerRemovalRepository(store: fixture.controlStore)
        let authority = try XCTUnwrap(removals.controlAuthority())
        let intent = try removals.revokeWorker(fixture.workerUUID, authority: authority, operationUUID: UUID())
        let reference = ClusterRunRemovalProof.Reference(projectUUID: UUID(), operationUUID: UUID(),
            confirmationSHA256: String(repeating: "d", count: 64))

        let controlAudit = TamperEvidentAuditTrail(store: fixture.controlStore, keyStore: InMemoryAuditSigningKeyStore())
        let workerAudit = TamperEvidentAuditTrail(store: fixture.workerStore, keyStore: InMemoryAuditSigningKeyStore())

        func transfer(
            store: SQLiteStateStore, cleanupOnly: Bool, recorder: (any ControlSecurityAuditRecording)? = nil,
            commit: @escaping @Sendable (ClusterRunRemovalProof, String) throws -> Void
        ) async throws {
            let removal = ClusterWorkerRemovalHandler(reset: ClusterWorkerReset(store: store)) { _ in
                throw WorkerRemovalLoopbackFixture.Failure.unexpectedRequest
            }
            try await fixture.withPeers(server: fixture.originalServer) { control, worker in
                async let serving: Void = ClusterEnrolledHeartbeat.serve(
                    on: worker, timeout: fixture.timeout, authorityForEpoch: { try fixture.authority(for: worker, epoch: $0) },
                    sample: { throw WorkerRemovalLoopbackFixture.Failure.unexpectedRequest }, removal: removal,
                    removalOnly: cleanupOnly, executionAuditRecorder: recorder ?? workerAudit
                )
                try await ClusterEnrolledHeartbeat.deliverRevokedRemoval(intent, on: control,
                    controlIdentity: fixture.client.localIdentity, timeout: fixture.timeout, runReferences: [reference],
                    commitRunProof: commit, recorder: controlAudit)
                try await serving
            }
        }

        do {
            try await transfer(store: fixture.workerStore, cleanupOnly: false) { proof, leaf in
                try ClusterControlRunJournal(store: fixture.controlStore).finishRemovedRuns(proof, removal: intent, authenticatedServerSHA256: leaf)
                throw WorkerRemovalLoopbackFixture.Failure.unexpectedRequest
            }
            XCTFail("The worker must wait for a durable controller acknowledgement.")
        } catch WorkerRemovalLoopbackFixture.Failure.unexpectedRequest {}

        let restarted = SQLiteStateStore(configuration: fixture.workerStore.configuration)
        let repository = ClusterWorkerResetRepository(store: restarted)
        let membership = ClusterWorkerMembershipRepository(store: restarted)
        let staged = try XCTUnwrap(repository.status())
        XCTAssertTrue(try repository.awaitingRunProofAck())
        XCTAssertThrowsError(try membership.workerCredential())
        XCTAssertEqual(try membership.workerRemovalCredential().nodeUUID, intent.workerUUID)
        XCTAssertThrowsError(try repository.credentialOwners(for: staged))
        let retained = try XCTUnwrap(repository.runRemovalProof(for: intent))
        XCTAssertTrue(retained.runs.isEmpty)

        try await fixture.withPeers(server: fixture.originalServer) { control, worker in
            async let serving: Void? = try? ClusterEnrolledHeartbeat.serve(
                on: worker, timeout: fixture.timeout, authorityForEpoch: { try fixture.authority(for: worker, epoch: $0) },
                sample: { throw WorkerRemovalLoopbackFixture.Failure.unexpectedRequest }, removalOnly: true
            )
            do {
                _ = try await fixture.heartbeat(on: control)
                XCTFail("A cleanup-only listener must refuse ordinary enrollment sessions.")
            } catch {}
            _ = await serving
        }

        let refusingAudit = RefuseRunProofAcknowledgementAudit(trail: workerAudit)
        do {
            try await transfer(store: restarted, cleanupOnly: true, recorder: refusingAudit) { proof, leaf in
                XCTAssertEqual(proof, retained)
                try ClusterControlRunJournal(store: fixture.controlStore).finishRemovedRuns(
                    proof, removal: intent, authenticatedServerSHA256: leaf
                )
            }
            XCTFail("The controller must not receive success before the worker records the proof acknowledgement.")
        } catch ClusterEnrolledLinkError.invalidHandshake {
        } catch NWError.posix(.ECONNRESET) {}
        XCTAssertTrue(refusingAudit.didRefuse.withLock { $0 })
        XCTAssertTrue(try repository.awaitingRunProofAck())
        XCTAssertEqual(try membership.workerRemovalCredential().nodeUUID, intent.workerUUID)

        try await transfer(store: restarted, cleanupOnly: true) { proof, leaf in
            XCTAssertEqual(proof, retained)
            XCTAssertTrue(try repository.awaitingRunProofAck())
            try ClusterControlRunJournal(store: fixture.controlStore).finishRemovedRuns(proof, removal: intent, authenticatedServerSHA256: leaf)
        }
        XCTAssertFalse(try repository.awaitingRunProofAck())
        XCTAssertThrowsError(try membership.workerRemovalCredential())
        XCTAssertThrowsError(try membership.workerCredential())
        XCTAssertFalse(try repository.credentialOwners(for: staged).isEmpty)

        func records(_ trail: TamperEvidentAuditTrail) throws -> [AuditRecord] {
            let bytes = try trail.exportVerified()
            XCTAssertEqual(try TamperEvidentAuditTrail.verifyExport(bytes).health, .healthy)
            return try JSONDecoder().decode(AuditExportBundle.self, from: bytes).records.map(\.record)
                .filter { $0.reasonCode.hasPrefix("cluster.link.worker-removal-run-proof.") }
        }
        let controlRecords = try records(controlAudit)
        let workerRecords = try records(workerAudit)
        XCTAssertEqual(controlRecords.map(\.outcome), [
            "issued", "unconfirmed", "issued", "unconfirmed", "issued", "acknowledged",
        ])
        let issued = controlRecords.filter { $0.outcome == "issued" }
        let accepted = workerRecords.filter { $0.outcome == "accepted" }
        XCTAssertEqual(issued.count, 3)
        XCTAssertEqual(Set(issued.compactMap(\.requestID)).count, 3)
        XCTAssertEqual(issued.map(\.requestID), accepted.map(\.requestID))
        XCTAssertEqual(issued.map(\.payloadDigest), accepted.map(\.payloadDigest))
        XCTAssertEqual(Set((issued + accepted).compactMap(\.operationRef)), [intent.id.uuidString.lowercased()])
        XCTAssertEqual(workerRecords.filter { $0.outcome == "proof-acknowledged" }.first?.requestID, issued.last?.requestID)
    }

    func testRevokedWorkerLosesLiveStreamsAndOnlyCleanupCanReconnect() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "hostwright-quic-removal-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try WorkerRemovalLoopbackFixture(root: root)
        let removals = ClusterWorkerRemovalRepository(store: fixture.controlStore)
        let endpoints = ClusterWorkerEndpointRepository(store: fixture.controlStore)
        let prior = try XCTUnwrap(removals.controlAuthority())
        let intent = try await fixture.withPeers(server: fixture.originalServer) { control, worker in
            async let accepted: Void = fixture.accept(on: worker, purpose: .heartbeat)
            let session = try await fixture.heartbeat(on: control)
            defer { session.cancel() }
            try await accepted
            try removals.requireActiveWorker(
                fixture.workerUUID, authority: prior, presentedLeaf: .server(session.worker.certificateSHA256)
            )
            let open = try await session.openStream()
            defer { open.cancel() }
            let observed = try await withQUICTimeout(fixture.timeout) {
                var streams = worker.inboundStreams.makeAsyncIterator()
                let available = await streams.next()
                return try XCTUnwrap(available)
            }
            defer { observed.cancel() }
            let message = Data([2])
            let delivered = try await withQUICTimeout(fixture.timeout) {
                try await open.sendFrame(message)
                return try await observed.receiveFrame()
            }
            XCTAssertEqual(delivered, message)

            let intent = try removals.revokeWorker(fixture.workerUUID, authority: prior, operationUUID: UUID())
            XCTAssertEqual(try removals.removal(for: fixture.workerUUID), intent)
            session.fence()
            do {
                _ = try await withQUICTimeout(fixture.timeout) { try await open.receive() }
                XCTFail("Revocation left the established stream open")
            } catch ClusterQUICLinkError.closed {}
            do {
                _ = try await session.openStream()
                XCTFail("A fenced session opened a new stream")
            } catch ClusterEnrolledLinkError.unauthorizedPeer {}
            return intent
        }

        let revokedAuthority = try XCTUnwrap(removals.controlAuthority())
        XCTAssertEqual(revokedAuthority.membershipEpoch, prior.membershipEpoch + 1)
        XCTAssertTrue(try endpoints.activeEndpoints(
            generation: revokedAuthority.authorityGeneration, after: nil, limit: 8, now: Date()
        ).isEmpty)
        try await fixture.withPeers(server: fixture.originalServer) { control, _ in
            guard case .server(let peer) = control.authenticatedPeer else { throw WorkerRemovalLoopbackFixture.Failure.unexpectedPeer }
            XCTAssertThrowsError(try removals.requireActiveWorker(
                fixture.workerUUID, authority: revokedAuthority, presentedLeaf: .server(peer.certificateSHA256)
            )) { XCTAssertEqual($0 as? ClusterWorkerRemovalError, .workerDenied) }
        }

        let endpoint = try XCTUnwrap(endpoints.revokedEndpoint(for: intent))
        XCTAssertEqual(endpoint.nodeUUID, intent.workerUUID)
        XCTAssertEqual(endpoint.serverSHA256, fixture.oldServerSHA256)
        let resetState = ClusterWorkerResetRepository(store: fixture.workerStore)
        XCTAssertNil(try resetState.status())
        let controlAudit = TamperEvidentAuditTrail(store: fixture.controlStore, keyStore: InMemoryAuditSigningKeyStore())
        let workerAudit = TamperEvidentAuditTrail(store: fixture.workerStore, keyStore: InMemoryAuditSigningKeyStore())
        // Native removal stages and acknowledges the exact reset. Its later runtime and Keychain cleanup is separate.
        let removal = ClusterWorkerRemovalHandler(reset: ClusterWorkerReset(store: fixture.workerStore)) { _ in
            throw WorkerRemovalLoopbackFixture.Failure.unexpectedRequest
        }
        try await fixture.withPeers(server: fixture.originalServer) { control, worker in
            async let serving: Void = ClusterEnrolledHeartbeat.serve(
                on: worker, timeout: fixture.timeout, authorityForEpoch: { try fixture.authority(for: worker, epoch: $0) },
                sample: { throw WorkerRemovalLoopbackFixture.Failure.unexpectedRequest }, removal: removal,
                executionAuditRecorder: workerAudit
            )
            try await ClusterEnrolledHeartbeat.deliverRevokedRemoval(
                intent, on: control, controlIdentity: fixture.client.localIdentity, timeout: fixture.timeout, recorder: controlAudit
            )
            try await serving
        }
        let staged = try XCTUnwrap(resetState.status())
        XCTAssertEqual(staged.id, intent.id)
        XCTAssertEqual(staged.nodeUUID, intent.workerUUID)
        let proof = ClusterEnrollmentToken.digest(try ControlPlaneCanonicalJSON.encode(intent))
        XCTAssertEqual(staged.removalProofSHA256, proof)
        XCTAssertFalse(staged.completed)

        var attempts = Set<String>()
        for (trail, outcomes) in [(controlAudit, ["issued", "acknowledged"]), (workerAudit, ["accepted", "staged"])] {
            let bytes = try trail.exportVerified()
            XCTAssertEqual(try TamperEvidentAuditTrail.verifyExport(bytes).health, .healthy)
            let records = try JSONDecoder().decode(AuditExportBundle.self, from: bytes).records.map(\.record)
                .filter { $0.reasonCode.hasPrefix("cluster.link.worker-removal.") }
            XCTAssertEqual(records.map(\.outcome), outcomes)
            for record in records {
                attempts.insert(try XCTUnwrap(record.requestID))
                XCTAssertEqual(record.subjectID, intent.controlNodeUUID.uuidString.lowercased())
                XCTAssertEqual(record.operationRef, intent.id.uuidString.lowercased())
                XCTAssertEqual(record.target, "cluster.node.\(intent.workerUUID.uuidString.lowercased())")
                XCTAssertEqual(record.payloadDigest, "sha256:\(proof)")
            }
        }
        XCTAssertEqual(attempts.count, 1)
    }
}

private struct WorkerRemovalLoopbackFixture: Sendable {
    enum Failure: Error {
        case unexpectedPeer, unexpectedRequest
    }

    let timeout: Duration = .seconds(5)
    let controlStore: SQLiteStateStore
    let workerStore: SQLiteStateStore
    let workerUUID: UUID
    let membershipEpoch: Int64
    let oldServerSHA256: String
    let originalServer: ClusterNodeAgentTransportSecurityAdapter
    let client: ClusterNodeAgentTransportSecurityAdapter
    let trust: ClusterCertificateTrustBundle

    var epoch: ClusterMembershipEpoch { .init(UInt64(membershipEpoch)) }

    init(root: URL) throws {
        let controlStore = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        let workerStore = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        try controlStore.migrate()
        try workerStore.migrate()
        let now = Date()
        let timestamp = try ClusterEnrollmentToken.milliseconds(now)
        let generation = try ClusterCertificateGeneration(1)
        var createdCA: WorkerRemovalLoopbackCA?
        let identity = try ClusterControlIdentityRepository(store: controlStore).initialize(
            productVersion: "0.0.3", hasPersistedCredentials: { false }, recover: { _, _ in nil }
        ) { cluster, node in
            let ca = try WorkerRemovalLoopbackCA(cluster: ClusterID(uuid: cluster), generation: generation, now: now)
            createdCA = ca
            return try ClusterControlCertificate(
                clusterUUID: cluster, nodeUUID: node, generation: 1, authorityDER: ca.authority.certificateDER
            )
        }
        let ca = try XCTUnwrap(createdCA)
        let enrollment = ClusterEnrollmentRepository(store: controlStore)
        let reservationDigest = ClusterEnrollmentToken.digest(Data(UUID().uuidString.utf8))
        let invitation = try enrollment.reserve(
            tokenID: UUID(), secretSHA256: reservationDigest, nodeName: "removal-loopback",
            nodeAddress: "127.0.0.1:8443", nowMilliseconds: timestamp,
            verifyAuthority: { invitation in
                guard invitation.authoritySHA256 == ca.authority.certificateSHA256 else { throw Failure.unexpectedPeer }
            }, saveSecret: {}
        )
        let cluster = ClusterID(uuid: invitation.clusterUUID)
        let controlNode = ClusterNodeID(uuid: identity.controlNodeUUID)
        let workerNode = ClusterNodeID(uuid: invitation.workerNodeUUID)
        let controlLeaf = try ca.leaf(node: controlNode, role: .nodeAgentClient, lifetime: 3_600, now: now)
        let oldServer = try ca.leaf(node: workerNode, role: .nodeAgentServer, lifetime: 3_600, now: now)
        let oldClient = try ca.leaf(node: workerNode, role: .nodeAgentClient, lifetime: 3_600, now: now)
        let enrolled = try enrollment.enroll(invitation, secretSHA256: reservationDigest, nowMilliseconds: { timestamp }) {
            try .init(
                authorityDER: ca.authority.certificateDER, serverDER: oldServer.handle.credential.certificateDER,
                clientDER: oldClient.handle.credential.certificateDER,
                leafExpiresAtMilliseconds: ClusterEnrollmentToken.milliseconds(oldServer.expiry)
            )
        }
        let old = enrolled.worker
        let membership = ClusterWorkerMembershipRepository(store: workerStore)
        try membership.prepare(invitation) { create in XCTAssertTrue(create) }
        try membership.install(
            invitation, membershipEpoch: enrolled.membershipEpoch, serverSHA256: oldServer.handle.credential.certificateSHA256,
            clientSHA256: oldClient.handle.credential.certificateSHA256, expiresAtMilliseconds: old.leafExpiresAtMilliseconds,
            authorityDER: old.authorityDER, activateCredentials: {}
        )
        let trust = try ClusterCertificateTrustBundle(clusterID: cluster, activeGeneration: generation, authorities: [ca.authority])
        self.controlStore = controlStore
        self.workerStore = workerStore
        self.workerUUID = invitation.workerNodeUUID
        self.membershipEpoch = enrolled.membershipEpoch
        self.oldServerSHA256 = oldServer.handle.credential.certificateSHA256
        self.trust = trust
        self.client = try .init(
            side: .client, clusterID: cluster, localNodeID: controlNode, peerNodeID: workerNode, peerGeneration: generation,
            localIdentity: controlLeaf.handle, trustBundle: trust, nowMilliseconds: UInt64(timestamp)
        )
        self.originalServer = try .init(
            side: .server, clusterID: cluster, localNodeID: workerNode, peerNodeID: controlNode, peerGeneration: generation,
            localIdentity: oldServer.handle, trustBundle: trust, nowMilliseconds: UInt64(timestamp)
        )
    }

    func withPeers<Value>(
        server: ClusterNodeAgentTransportSecurityAdapter,
        _ operation: (ClusterQUICLink, ClusterQUICLink) async throws -> Value
    ) async throws -> Value {
        let (listener, port) = try await ClusterQUICListener.listenLoopbackForTests(adapter: server)
        defer { listener.cancel() }
        return try await withConnectedPeers(listener: listener, port: port, operation)
    }

    func withConnectedPeers<Value>(
        listener: ClusterQUICListener, port: UInt16,
        _ operation: (ClusterQUICLink, ClusterQUICLink) async throws -> Value
    ) async throws -> Value {
        async let accepted = withQUICTimeout(timeout) {
            var links = listener.links.makeAsyncIterator()
            let link = await links.next()
            return try XCTUnwrap(link)
        }
        let control = try await ClusterQUICLink.connect(host: "127.0.0.1", port: port, adapter: client, handshakeTimeout: timeout)
        defer { control.cancel() }
        let worker = try await accepted
        defer { worker.cancel() }
        return try await operation(control, worker)
    }

    func heartbeat(on link: ClusterQUICLink) async throws -> ClusterEnrolledHeartbeat.ControlSession {
        try await ClusterEnrolledHeartbeat.establishControl(
            on: link, controlIdentity: client.localIdentity, membershipEpoch: epoch, timeout: timeout
        )
    }

    func authority(for link: ClusterQUICLink, epoch proposed: ClusterMembershipEpoch) throws -> ClusterSessionAuthority {
        guard proposed == epoch, case .client(let clientPeer) = link.authenticatedPeer,
              clientPeer.peer.identity == client.localIdentity.certificateIdentity,
              clientPeer.peer.certificateSHA256 == client.localIdentity.certificateSHA256,
              clientPeer.peer.authorityCertificateSHA256 == trust.authorities.first?.certificateSHA256 else {
            throw Failure.unexpectedPeer
        }
        return try ClusterSessionAuthority(
            clusterID: trust.clusterID, nodeID: clientPeer.peer.identity.nodeID,
            membershipEpoch: proposed, credentials: ClusterSessionCredentialCatalog([clientPeer.sessionCredential]),
            credentialGenerationAuthorizer: WorkerRemovalLoopbackGenerationGate(peer: clientPeer.peer)
        )
    }

    func accept(on link: ClusterQUICLink, purpose: ClusterEnrolledLinkHandshake.Purpose) async throws {
        let session = try await acceptedSession(on: link, purpose: purpose)
        try await session.close()
    }

    private func acceptedSession(
        on link: ClusterQUICLink, purpose: ClusterEnrolledLinkHandshake.Purpose
    ) async throws -> ClusterLinkWorkerSession {
        let (session, _) = try await ClusterEnrolledLinkHandshake.acceptEnrolledSession(
            on: link, timeout: timeout, authorityForEpoch: { try authority(for: link, epoch: $0) }
        ) { proposed in
            guard proposed == purpose else { throw Failure.unexpectedRequest }
        }
        return session
    }
}

private struct WorkerRemovalLoopbackGenerationGate: ClusterSessionCredentialGenerationAuthorizing {
    let peer: ClusterCertificatePeer

    func permits(_ credential: ClusterSessionCredential, nowMilliseconds: UInt64) throws -> Bool {
        try credential == peer.sessionCredential()
            && peer.notValidBeforeMilliseconds <= nowMilliseconds && nowMilliseconds < peer.notValidAfterMilliseconds
    }
}

private struct WorkerRemovalLoopbackCA {
    struct Leaf: Sendable {
        let handle: ClusterCertificateIdentityHandle
        let expiry: Date
    }

    let cluster: ClusterID
    let generation: ClusterCertificateGeneration
    let authority: ClusterCertificateAuthority
    let certificate: Certificate
    let key: Certificate.PrivateKey

    init(cluster: ClusterID, generation: ClusterCertificateGeneration, now: Date) throws {
        let key = try Certificate.PrivateKey(Self.inMemoryKey())
        let name = try DistinguishedName { CommonName("Hostwright Loopback Removal CA") }
        let certificate = try Certificate(
            version: .v3, serialNumber: .init(), publicKey: key.publicKey,
            notValidBefore: now.addingTimeInterval(-60), notValidAfter: now.addingTimeInterval(8 * 86_400),
            issuer: name, subject: name, signatureAlgorithm: .ecdsaWithSHA256,
            extensions: Certificate.Extensions {
                Critical(BasicConstraints.isCertificateAuthority(maxPathLength: 0))
                Critical(KeyUsage(keyCertSign: true, cRLSign: true))
                SubjectAlternativeNames([.uniformResourceIdentifier(ClusterCertificateAuthority.identityURI(
                    clusterID: cluster, generation: generation
                ))])
                SubjectKeyIdentifier(hash: key.publicKey)
            }, issuerPrivateKey: key
        )
        self.cluster = cluster
        self.generation = generation
        self.key = key
        self.certificate = certificate
        self.authority = try .init(
            clusterID: cluster, generation: generation, certificateDER: Data(certificate.serializeAsPEM().derBytes)
        )
    }

    func leaf(node: ClusterNodeID, role: ClusterCertificateRole, lifetime: TimeInterval, now: Date) throws -> Leaf {
        let privateKey = try Self.inMemoryKey()
        let leafKey = try Certificate.PrivateKey(privateKey)
        let identity = try ClusterCertificateIdentity(clusterID: cluster, nodeID: node, role: role, generation: generation)
        let authorityKeyIdentifier = try XCTUnwrap(certificate.extensions.subjectKeyIdentifier?.keyIdentifier)
        let subject = try DistinguishedName { CommonName("Hostwright Loopback Removal \(role.rawValue)") }
        let certificate = try Certificate(
            version: .v3, serialNumber: .init(), publicKey: leafKey.publicKey,
            notValidBefore: now.addingTimeInterval(-30), notValidAfter: now.addingTimeInterval(lifetime),
            issuer: self.certificate.subject, subject: subject, signatureAlgorithm: .ecdsaWithSHA256,
            extensions: Certificate.Extensions {
                Critical(BasicConstraints.notCertificateAuthority)
                Critical(KeyUsage(digitalSignature: true))
                try ExtendedKeyUsage(role == .nodeAgentServer ? [.serverAuth] : [.clientAuth])
                SubjectAlternativeNames([.uniformResourceIdentifier(identity.uri)])
                SubjectKeyIdentifier(hash: leafKey.publicKey)
                AuthorityKeyIdentifier(keyIdentifier: authorityKeyIdentifier)
            }, issuerPrivateKey: key
        )
        let der = try Data(certificate.serializeAsPEM().derBytes)
        let securityCertificate = try XCTUnwrap(SecCertificateCreateWithData(nil, der as CFData))
        let signingIdentity = try XCTUnwrap(SecIdentityCreate(nil, securityCertificate, privateKey))
        let certificateAuthority = try XCTUnwrap(SecCertificateCreateWithData(nil, authority.certificateDER as CFData))
        // Transport validates the DER and SecIdentity, and does not resolve these opaque fields.
        let references = try ClusterCertificateOwnedReferences(
            keyPersistentReference: Data([1]), certificatePersistentReference: Data([2])
        )
        let credential = try ClusterCertificateLeafCredential(identity: identity, certificateDER: der, references: references)
        return Leaf(
            handle: ClusterCertificateIdentityHandle(identity: signingIdentity, certificateChain: [certificateAuthority], credential: credential),
            expiry: try Certificate(derEncoded: Array(der)).notValidAfter
        )
    }

    private static func inMemoryKey() throws -> SecKey {
        let properties: [CFString: Any] = [kSecAttrIsPermanent: false, kSecAttrIsSensitive: true, kSecAttrIsExtractable: false]
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: 256,
            kSecAttrIsSensitive: true, kSecAttrIsExtractable: false, kSecPrivateKeyAttrs: properties
        ]
        let key = try XCTUnwrap(SecKeyCreateRandomKey(attributes as CFDictionary, nil))
        let actual = try XCTUnwrap(SecKeyCopyAttributes(key) as NSDictionary?)
        XCTAssertEqual((actual[kSecAttrIsPermanent] as? NSNumber)?.boolValue, false)
        XCTAssertEqual((actual[kSecAttrIsExtractable] as? NSNumber)?.boolValue, false)
        return key
    }
}

private final class RefuseRunProofAcknowledgementAudit: ControlSecurityAuditRecording {
    let trail: TamperEvidentAuditTrail
    let didRefuse = Mutex(false)

    init(trail: TamperEvidentAuditTrail) {
        self.trail = trail
    }

    func record(_ event: ControlSecurityAuditEvent) throws -> AuditRecord {
        if event.outcome == "proof-acknowledged" {
            didRefuse.withLock { $0 = true }
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        return try trail.record(event)
    }
}
