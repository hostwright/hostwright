import Foundation
import Network
@preconcurrency import Security
import XCTest
import X509

@testable import HostwrightCluster
import HostwrightControlPlane
import HostwrightObservability
import HostwrightScheduler
@testable import HostwrightState

final class ClusterRotationQUICInMemoryTests: XCTestCase {
    func testRotationFramesDistinguishTheLinkAndPersistedRotationTraces() throws {
        let link = UUID()
        let rotation = UUID()
        let prepare = ClusterWorkerRotationWire.Request(id: UUID(), clusterOperationUUID: link, action: .prepare)
        XCTAssertNoThrow(try prepare.requireMatchingLink(link))
        XCTAssertThrowsError(try prepare.requireMatchingLink(UUID()))

        let confirm = ClusterWorkerRotationWire.Request(id: UUID(), clusterOperationUUID: rotation, action: .confirm(rotation))
        XCTAssertNoThrow(try confirm.requireMatchingLink(link))
        XCTAssertNoThrow(try confirm.requireMatchingLink(UUID()))
        let wrongRequest = ClusterWorkerRotationWire.Request(id: confirm.id, clusterOperationUUID: link, action: .confirm(rotation))
        XCTAssertThrowsError(try wrongRequest.requireMatchingLink(link))

        let reply = ClusterWorkerRotationWire.Reply(id: confirm.id, clusterOperationUUID: rotation, outcome: .confirmed(rotation))
        let encoded = try ControlPlaneCanonicalJSON.encode(reply)
        let decoded = try JSONDecoder().decode(ClusterWorkerRotationWire.Reply.self, from: encoded)
        XCTAssertNoThrow(try decoded.requireMatching(confirm))
        XCTAssertThrowsError(try decoded.requireMatching(wrongRequest))
    }

    func testRotationRecoversFromInterruptedSQLiteWrites() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "hostwright-rotation-state-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try RotationLoopbackFixture(root: root)
        let original = try fixture.membership.workerCredential()
        let requestBytes = try ControlPlaneCanonicalJSON.encode(fixture.requests)
        let requestJSON = String(decoding: requestBytes, as: UTF8.self)
        let now = try ClusterEnrollmentToken.milliseconds(Date())
        var preparedOwners: [UUID] = []

        func prepare() throws -> ClusterWorkerCertificateRotationRepository.Stage {
            try fixture.workerRotation.begin(now: now, expectedMembershipEpoch: original.membershipEpoch) { stage in
                XCTAssertEqual(stage.membership, original)
                preparedOwners.append(stage.id)
                return requestJSON
            }
        }

        try interruptWrite(in: fixture.workerStore, before: "UPDATE OF requests_json ON cluster_worker_certificate_rotation") {
            _ = try prepare()
        }
        let id = try XCTUnwrap(preparedOwners.first)
        XCTAssertEqual(try fixture.membership.workerCredential(), original)
        XCTAssertNil(try fixture.workerRotation.proof(id: id))
        let prepared = try prepare()
        XCTAssertEqual(prepared.id, id)
        XCTAssertEqual(prepared.requestsJSON, requestJSON)
        XCTAssertEqual(preparedOwners, [id, id])

        let replacement = try fixture.verifiedReplacement(fixture.replacement)
        var issues = 0
        func issue() throws -> String {
            try fixture.controlRotation.prepareControlRotation(
                nodeUUID: fixture.workerUUID, presentedSHA256: original.serverSHA256, rotationUUID: id,
                requestsSHA256: ClusterEnrollmentToken.digest(requestBytes), now: now,
                authorize: { scope in XCTAssertEqual(scope.authoritySHA256, original.authoritySHA256) }
            ) { _ in
                issues += 1
                return replacement
            }
        }

        try interruptWrite(in: fixture.controlStore, before: "INSERT ON cluster_control_certificate_rotations") {
            _ = try issue()
        }
        XCTAssertThrowsError(try fixture.candidate(id))
        let issued = try issue()
        XCTAssertEqual(try issue(), issued)
        XCTAssertEqual(issues, 2)

        var installedOwners: [UUID] = []
        func stage() throws {
            try fixture.workerRotation.stage(id: id, now: now, expectedMembershipEpoch: original.membershipEpoch) { _ in
                replacement
            } install: { stage in
                installedOwners.append(stage.id)
            }
        }

        try interruptWrite(in: fixture.workerStore, before: "UPDATE OF certificates_json ON cluster_worker_certificate_rotation", stage)
        XCTAssertNil(try fixture.workerRotation.proof(id: id))
        XCTAssertEqual(try fixture.membership.workerCredential(), original)
        try stage()
        XCTAssertEqual(installedOwners, [id, id])
        XCTAssertEqual(try fixture.workerRotation.proof(id: id)?.promoted, false)

        let expired = original.expiresAtMilliseconds + 1_000
        let resumed = Date(timeIntervalSince1970: Double(expired) / 1_000)
        XCTAssertThrowsError(try fixture.controlRotation.enrolledWorkerServer(nodeUUID: fixture.workerUUID, nowMilliseconds: expired))
        let endpoints = try ClusterWorkerEndpointRepository(store: fixture.controlStore).activeEndpoints(
            generation: original.generation, after: nil, limit: 1, now: resumed
        )
        XCTAssertEqual(endpoints.map(\.nodeUUID), [fixture.workerUUID])

        let verifier = try ClusterMutualTLSVerifier(trustBundle: fixture.trust)
        let successor = try verifier.verify(
            peerCertificateDER: fixture.replacement.nodeAgentServerDER,
            expectedIdentity: fixture.replacementServer.localIdentity.certificateIdentity, nowMilliseconds: UInt64(expired)
        )
        let controller = ClusterControlCertificateRotation(store: fixture.controlStore)
        func publish() throws {
            try controller.publish(rotationUUID: id, authenticatedWorker: successor, now: resumed)
        }

        try interruptWrite(in: fixture.controlStore, before: "UPDATE OF committed ON cluster_control_certificate_rotations", publish)
        XCTAssertFalse(try fixture.candidate(id).committed)
        XCTAssertEqual(try fixture.controlRotation.enrolledWorkerServer(nodeUUID: fixture.workerUUID, nowMilliseconds: now).fingerprint,
                       original.serverSHA256)
        try publish()
        XCTAssertTrue(try fixture.candidate(id).committed)
        XCTAssertEqual(try fixture.controlRotation.enrolledWorkerServer(nodeUUID: fixture.workerUUID, nowMilliseconds: expired).fingerprint,
                       successor.certificateSHA256)

        func promote() throws {
            try fixture.workerRotation.promote(id: id, now: expired, expectedMembershipEpoch: original.membershipEpoch) { active in
                XCTAssertEqual(active.controlNodeUUID, original.controlNodeUUID)
            } verifyInstalled: { _ in replacement }
        }

        try interruptWrite(in: fixture.workerStore, before: "UPDATE OF credential_owner_uuid ON cluster_membership", promote)
        XCTAssertEqual(try fixture.membership.workerCredential(), original)
        try promote()
        let active = try fixture.membership.workerCredential()
        XCTAssertEqual(active.owner, id)
        XCTAssertEqual(active.serverSHA256, successor.certificateSHA256)
        XCTAssertEqual(active.clientSHA256, fixture.newClientSHA256)
        XCTAssertEqual(active.membershipEpoch, original.membershipEpoch)

        var retiredOwners: [UUID] = []
        func retire() throws {
            try fixture.workerRotation.cleanupRetired { _, owner in retiredOwners.append(owner) }
        }

        try interruptWrite(in: fixture.workerStore, before: "DELETE ON cluster_worker_credential_owners", retire)
        try retire()
        try retire()
        XCTAssertEqual(retiredOwners, [original.owner, original.owner])
        XCTAssertEqual(try fixture.membership.workerCredential(), active)
    }

    private func interruptWrite(in store: SQLiteStateStore, before operation: String, _ action: () throws -> Void) throws {
        try store.withValidatedConnection { connection in
            try connection.run("""
                CREATE TRIGGER interrupt_rotation_write BEFORE \(operation)
                BEGIN SELECT RAISE(ABORT, 'rotation write interrupted'); END
                """)
        }
        XCTAssertThrowsError(try action()) { error in
            XCTAssertTrue(String(describing: error).contains("rotation write interrupted"), "\(error)")
        }
        try store.withValidatedConnection { try $0.run("DROP TRIGGER interrupt_rotation_write") }
    }

    func testRotationPublishesOnlyTheStagedPeerAndResumesAfterLosingConfirmation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "hostwright-rotation-loopback-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try RotationLoopbackFixture(root: root)

        let first = try await fixture.withPeers(server: fixture.originalServer) { control, worker in
            async let serving: Void = fixture.servePreparation(on: worker, stage: nil)
            let session = try await fixture.heartbeat(on: control)
            defer { session.cancel() }
            let request = try await session.prepareRotation(timeout: fixture.timeout)
            try await serving
            return request
        }
        XCTAssertEqual(try fixture.membership.workerCredential().owner, fixture.originalOwner)
        let replayed = try await fixture.prepareAndStage(delivery: .dropAfterStage)
        XCTAssertEqual(replayed, first)
        let staged = try fixture.controlRotation.controlRotationCandidate(
            nodeUUID: fixture.workerUUID, nowMilliseconds: ClusterEnrollmentToken.milliseconds(Date())
        )
        XCTAssertEqual(staged.rotationUUID, first.rotationUUID)
        XCTAssertEqual(staged.serverSHA256, fixture.newServerSHA256)
        XCTAssertFalse(staged.committed)
        XCTAssertEqual(try fixture.membership.workerCredential().owner, fixture.originalOwner)
        XCTAssertEqual(try fixture.workerRotation.proof(id: first.rotationUUID)?.promoted, false)
        XCTAssertTrue(try rotationEvents(fixture.controlStore).isEmpty)
        XCTAssertTrue(try rotationEvents(fixture.workerStore).isEmpty)

        try await fixture.withPeers(server: fixture.replacementServer) { control, worker in
            let serving = Task {
                try await ClusterEnrolledHeartbeat.serve(
                    on: worker, timeout: fixture.timeout,
                    authorityForEpoch: { try fixture.authority(for: worker, epoch: $0) },
                    sample: { throw RotationLoopbackFixture.Failure.unexpectedRequest },
                    rotation: .init(
                        service: ClusterWorkerCertificateRotation(store: fixture.workerStore), localWorker: fixture.workerUUID,
                        localMembershipEpoch: fixture.membershipEpoch, localServerSHA256: fixture.newServerSHA256,
                        proofOnly: true
                    )
                )
            }
            defer { serving.cancel() }
            do {
                _ = try await fixture.heartbeat(on: control)
                XCTFail("A staged proof listener accepted an ordinary heartbeat")
            } catch {}
            control.cancel()
            do {
                try await serving.value
                XCTFail("The proof-only listener did not reject the heartbeat purpose")
            } catch {
                XCTAssertEqual(error as? ClusterEnrolledLinkError, .unauthorizedPeer)
            }
        }

        try await fixture.withPeers(server: fixture.originalServer) { control, worker in
            async let serving: Void = fixture.accept(on: worker, purpose: .rotation)
            do {
                try await fixture.confirm(on: control, rotationUUID: first.rotationUUID)
                XCTFail("The predecessor published the pending rotation")
            } catch {
                XCTAssertEqual(error as? ClusterCertificateRotationError, .unavailable)
            }
            try await serving
        }
        XCTAssertEqual(try fixture.candidate(first.rotationUUID).committed, false)

        try await fixture.withPeers(server: fixture.replacementServer) { control, worker in
            async let serving: Void = fixture.serveConfirmation(on: worker, rotationUUID: first.rotationUUID, delivery: .dropBeforePromotion)
            do {
                try await fixture.confirm(on: control, rotationUUID: first.rotationUUID)
                XCTFail("Confirmation completed after the worker lost the connection")
            } catch {}
            try await serving
        }
        XCTAssertEqual(try fixture.candidate(first.rotationUUID).committed, true)
        XCTAssertEqual(try fixture.membership.workerCredential().owner, fixture.originalOwner)
        XCTAssertEqual(try fixture.workerRotation.proof(id: first.rotationUUID)?.promoted, false)
        XCTAssertEqual(try rotationEvents(fixture.controlStore).map(\.clusterOperationUUID), [first.rotationUUID])
        XCTAssertTrue(try rotationEvents(fixture.workerStore).isEmpty)

        try await fixture.withPeers(server: fixture.replacementServer) { control, worker in
            async let serving: Void = fixture.serveConfirmation(on: worker, rotationUUID: first.rotationUUID, delivery: .reply)
            try await fixture.confirm(on: control, rotationUUID: first.rotationUUID)
            try await serving
        }
        let active = try fixture.membership.workerCredential()
        XCTAssertEqual(active.owner, first.rotationUUID)
        XCTAssertEqual(active.serverSHA256, fixture.newServerSHA256)
        XCTAssertEqual(active.clientSHA256, fixture.newClientSHA256)
        XCTAssertEqual(active.membershipEpoch, fixture.membershipEpoch)
        XCTAssertEqual(try fixture.workerRotation.proof(id: first.rotationUUID)?.promoted, true)
        for store in [fixture.controlStore, fixture.workerStore] {
            let events = try rotationEvents(store)
            XCTAssertEqual(events.map(\.clusterOperationUUID), [first.rotationUUID])
            XCTAssertEqual(events.map(\.nodeUUID), [fixture.workerUUID])
        }
        let removal = ClusterWorkerRemovalRepository(store: fixture.controlStore)
        let controlAuthority = try XCTUnwrap(removal.controlAuthority())
        XCTAssertThrowsError(try removal.requireActiveWorker(
            fixture.workerUUID, authority: controlAuthority, presentedLeaf: .server(fixture.oldServerSHA256)
        ))
        XCTAssertNoThrow(try removal.requireActiveWorker(
            fixture.workerUUID, authority: controlAuthority, presentedLeaf: .server(fixture.newServerSHA256)
        ))
    }

    func testRotationReconnectsWithThePromotedLeafAfterLosingItsAcknowledgement() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hostwright-promoted-rotation-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try RotationLoopbackFixture(root: root)
        let staged = try await fixture.prepareAndStage()
        let rotation = staged.rotationUUID
        XCTAssertFalse(try fixture.candidate(rotation).committed)
        XCTAssertEqual(try fixture.membership.workerCredential().owner, fixture.originalOwner)

        try await fixture.withPeers(server: fixture.replacementServer) { control, worker in
            async let serving: Void = fixture.serveConfirmation(on: worker, rotationUUID: rotation, delivery: .dropAfterPromotion)
            do {
                try await fixture.confirm(on: control, rotationUUID: rotation)
                XCTFail("The controller received a confirmation that the worker dropped after promotion.")
            } catch {}
            try await serving
        }

        let reopenedControl = SQLiteStateStore(configuration: fixture.controlStore.configuration)
        let reopenedWorker = SQLiteStateStore(configuration: fixture.workerStore.configuration)
        for store in [reopenedControl, reopenedWorker] {
            let events = try rotationEvents(store)
            XCTAssertEqual(events.map(\.clusterOperationUUID), [rotation])
            XCTAssertEqual(events.map(\.nodeUUID), [fixture.workerUUID])
        }
        let memberships = ClusterWorkerMembershipRepository(store: reopenedWorker)
        let workerRotation = ClusterWorkerCertificateRotationRepository(store: reopenedWorker)
        let active = try memberships.workerCredential()
        XCTAssertEqual(active.owner, rotation)
        XCTAssertEqual(active.serverSHA256, fixture.newServerSHA256)
        XCTAssertEqual(active.clientSHA256, fixture.newClientSHA256)
        XCTAssertEqual(active.membershipEpoch, fixture.membershipEpoch)
        XCTAssertEqual(try workerRotation.proof(id: rotation)?.promoted, true)
        XCTAssertNil(try workerRotation.proof(id: nil))

        let removals = ClusterWorkerRemovalRepository(store: reopenedControl)
        let authority = try XCTUnwrap(removals.controlAuthority())
        let rotations = ClusterCertificateRotationRepository(store: reopenedControl)
        let now = Date()
        let timestamp = try ClusterEnrollmentToken.milliseconds(now)
        let candidate = try rotations.controlRotationCandidate(nodeUUID: fixture.workerUUID, nowMilliseconds: timestamp)
        XCTAssertTrue(candidate.committed)
        XCTAssertEqual(candidate.rotationUUID, rotation)
        XCTAssertEqual(candidate.serverSHA256, active.serverSHA256)
        XCTAssertEqual(try rotations.enrolledWorkerServer(nodeUUID: fixture.workerUUID, nowMilliseconds: timestamp).fingerprint,
                       active.serverSHA256)
        XCTAssertThrowsError(try removals.requireActiveWorker(
            fixture.workerUUID, authority: authority, presentedLeaf: .server(fixture.oldServerSHA256)
        )) {
            XCTAssertEqual($0 as? ClusterWorkerRemovalError, .workerDenied)
        }

        let observed = ISO8601DateFormatter().string(from: now)
        let report = try ClusterNodeCapacityReport(
            capacity: SchedulerNodeCapacitySnapshot(
                nodeID: fixture.workerUUID, capacity: ResourceVector(["cpu": 4, "memory": 4_294_967_296]),
                generation: 1, observedAt: observed
            ), pressure: SchedulerHostPressureRecord(
                nodeID: fixture.workerUUID, posture: SchedulerHostPosture(), generation: 1, observedAt: observed,
                evidenceDigest: String(repeating: "a", count: 64), policyState: SchedulerHostPressurePolicyState(
                    version: SchedulerHostPressurePolicyState.currentVersion, reasonCodes: [.allowed],
                    nextHysteresisState: SchedulerHostPressureHysteresisState(
                        posture: .allowed, consecutiveClearObservations: 0, version: SchedulerHostPressurePolicyState.currentVersion
                    )
                )
            )
        )
        let roster = ClusterNodeRepository(store: reopenedControl)
        try await fixture.withPeers(server: fixture.replacementServer) { control, worker in
            async let serving: Void = ClusterEnrolledHeartbeat.serve(
                on: worker, timeout: fixture.timeout,
                authorityForEpoch: { epoch in
                    guard try memberships.workerCredential() == active, try workerRotation.proof(id: nil) == nil else {
                        throw RotationLoopbackFixture.Failure.unexpectedPeer
                    }
                    return try fixture.authority(for: worker, epoch: epoch)
                }, sample: { report }
            )
            let session = try await fixture.heartbeat(on: control)
            defer { session.cancel() }
            XCTAssertEqual(session.worker.certificateSHA256, active.serverSHA256)
            let received = try await session.readCompatibleCapacity(timeout: fixture.timeout)
            XCTAssertEqual(received.capacity, report.capacity)
            XCTAssertEqual(received.pressure, report.pressure)
            try roster.recordWorkerReport(
                received, authenticatedWorker: .init(
                    clusterUUID: authority.clusterUUID, nodeUUID: fixture.workerUUID, certificateGeneration: authority.authorityGeneration,
                    authoritySHA256: session.worker.authorityCertificateSHA256, presentedLeaf: .server(session.worker.certificateSHA256)
                ), authority: authority
            )
            session.cancel()
            worker.cancel()
            try await serving
        }

        XCTAssertEqual(try roster.load(nameOrUUID: fixture.workerUUID.uuidString)?.condition, "Ready")
        XCTAssertEqual(try memberships.workerCredential(), active)
        XCTAssertEqual(try reopenedControl.withValidatedConnection(readOnly: true) {
            try $0.query("SELECT rotation_uuid, committed FROM cluster_control_certificate_rotations")
        }, [[rotation.uuidString.lowercased(), "1"]])
        XCTAssertEqual(try reopenedWorker.withValidatedConnection(readOnly: true) {
            try $0.query("SELECT rotation_uuid FROM cluster_worker_certificate_rotation")
        }, [[rotation.uuidString.lowercased()]])
        let owners = try reopenedWorker.withValidatedConnection(readOnly: true) {
            try $0.query("SELECT owner_uuid FROM cluster_worker_credential_owners ORDER BY owner_uuid")
        }
        let expectedOwners: [[String?]] = [fixture.originalOwner, rotation].map { $0.uuidString.lowercased() }.sorted().map { [$0] }
        XCTAssertEqual(owners, expectedOwners)
        let page = try ClusterRemoteEventPage.readWorker(store: reopenedWorker, node: fixture.workerUUID, after: nil)
        let events = page.events.filter { $0.type == ClusterEventKind.nodeCertificateRotated.rawValue }
        XCTAssertEqual(events.compactMap { ClusterEventPayload.decode($0.payloadJSONRedacted)?.clusterOperationUUID }, [rotation])
    }

    private func rotationEvents(_ store: SQLiteStateStore) throws -> [ClusterEventPayload] {
        try store.events.loadAll().filter { $0.type == ClusterEventKind.nodeCertificateRotated.rawValue }
            .map { try XCTUnwrap(ClusterEventPayload.decode($0)) }
    }
}

/// The test peer uses the real handshake and state repositories. Its response loop stands in
/// for the worker's file-backed credential service, so no persistent identity is needed.
private struct RotationLoopbackFixture: Sendable {
    enum Failure: Error {
        case unexpectedPeer, unexpectedRequest
    }

    enum StageDelivery: Equatable, Sendable {
        case reply, dropAfterStage
    }

    enum ConfirmationDelivery: Equatable, Sendable {
        case reply, dropBeforePromotion, dropAfterPromotion
    }

    let timeout: Duration = .seconds(5)
    let controlStore: SQLiteStateStore
    let workerStore: SQLiteStateStore
    let workerUUID: UUID
    let originalOwner: UUID
    let membershipEpoch: Int64
    let oldServerSHA256: String
    let newServerSHA256: String
    let newClientSHA256: String
    let originalServer: ClusterNodeAgentTransportSecurityAdapter
    let replacementServer: ClusterNodeAgentTransportSecurityAdapter
    let client: ClusterNodeAgentTransportSecurityAdapter
    let requests: ClusterWorkerCertificateRequests
    let replacement: ClusterWorkerEnrollmentCertificates
    let trust: ClusterCertificateTrustBundle

    var membership: ClusterWorkerMembershipRepository {
        .init(store: SQLiteStateStore(configuration: workerStore.configuration))
    }

    var workerRotation: ClusterWorkerCertificateRotationRepository {
        .init(store: SQLiteStateStore(configuration: workerStore.configuration))
    }

    var controlRotation: ClusterCertificateRotationRepository {
        .init(store: SQLiteStateStore(configuration: controlStore.configuration))
    }

    var epoch: ClusterMembershipEpoch { .init(UInt64(membershipEpoch)) }

    init(root: URL) throws {
        let controlStore = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        let workerStore = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        try controlStore.migrate()
        try workerStore.migrate()
        let now = Date()
        let timestamp = try ClusterEnrollmentToken.milliseconds(now)
        let generation = try ClusterCertificateGeneration(1)
        var createdCA: RotationLoopbackCA?
        let identity = try ClusterControlIdentityRepository(store: controlStore).initialize(
            productVersion: "0.0.3", hasPersistedCredentials: { false }, recover: { _, _ in nil }
        ) { cluster, node in
            let ca = try RotationLoopbackCA(cluster: ClusterID(uuid: cluster), generation: generation, now: now)
            createdCA = ca
            return try ClusterControlCertificate(
                clusterUUID: cluster, nodeUUID: node, generation: 1, authorityDER: ca.authority.certificateDER
            )
        }
        let ca = try XCTUnwrap(createdCA)
        let enrollment = ClusterEnrollmentRepository(store: controlStore)
        let reservationDigest = ClusterEnrollmentToken.digest(Data(UUID().uuidString.utf8))
        let invitation = try enrollment.reserve(
            tokenID: UUID(), secretSHA256: reservationDigest, nodeName: "rotation-loopback",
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
        let newServer = try ca.leaf(node: workerNode, role: .nodeAgentServer, lifetime: 7 * 86_400, now: now)
        let newClient = try ca.leaf(node: workerNode, role: .nodeAgentClient, lifetime: 7 * 86_400, now: now)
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
        self.originalOwner = invitation.tokenID
        self.membershipEpoch = enrolled.membershipEpoch
        self.oldServerSHA256 = oldServer.handle.credential.certificateSHA256
        self.newServerSHA256 = newServer.handle.credential.certificateSHA256
        self.newClientSHA256 = newClient.handle.credential.certificateSHA256
        self.trust = trust
        self.client = try .init(
            side: .client, clusterID: cluster, localNodeID: controlNode, peerNodeID: workerNode, peerGeneration: generation,
            localIdentity: controlLeaf.handle, trustBundle: trust, nowMilliseconds: UInt64(timestamp)
        )
        self.originalServer = try .init(
            side: .server, clusterID: cluster, localNodeID: workerNode, peerNodeID: controlNode, peerGeneration: generation,
            localIdentity: oldServer.handle, trustBundle: trust, nowMilliseconds: UInt64(timestamp)
        )
        self.replacementServer = try .init(
            side: .server, clusterID: cluster, localNodeID: workerNode, peerNodeID: controlNode, peerGeneration: generation,
            localIdentity: newServer.handle, trustBundle: trust, nowMilliseconds: UInt64(timestamp)
        )
        self.requests = try .init(
            nodeAgentServerDER: ClusterWorkerCertificateRequests.makeRequest(
                privateKey: newServer.key, clusterID: cluster, nodeID: workerNode, role: .nodeAgentServer
            ),
            nodeAgentClientDER: ClusterWorkerCertificateRequests.makeRequest(
                privateKey: newClient.key, clusterID: cluster, nodeID: workerNode, role: .nodeAgentClient
            )
        )
        self.replacement = try .init(
            authorityDER: ca.authority.certificateDER, nodeAgentServerDER: newServer.handle.credential.certificateDER,
            nodeAgentClientDER: newClient.handle.credential.certificateDER
        )
    }

    func withPeers<Value>(
        server: ClusterNodeAgentTransportSecurityAdapter,
        _ operation: (ClusterQUICLink, ClusterQUICLink) async throws -> Value
    ) async throws -> Value {
        let (listener, port) = try await ClusterQUICListener.listenLoopbackForTests(adapter: server)
        defer { listener.cancel() }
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

    func candidate(_ id: UUID) throws -> ClusterCertificateRotationRepository.ControlRotationCandidate {
        try controlRotation.controlRotationCandidate(
            nodeUUID: workerUUID, rotationUUID: id, nowMilliseconds: ClusterEnrollmentToken.milliseconds(Date())
        )
    }

    func heartbeat(on link: ClusterQUICLink) async throws -> ClusterEnrolledHeartbeat.ControlSession {
        try await ClusterEnrolledHeartbeat.establishControl(
            on: link, controlIdentity: client.localIdentity, membershipEpoch: epoch, timeout: timeout
        )
    }

    func confirm(on link: ClusterQUICLink, rotationUUID: UUID) async throws {
        try await ClusterEnrolledHeartbeat.confirmRotation(
            rotationUUID, on: link, controlIdentity: client.localIdentity, membershipEpoch: epoch, timeout: timeout
        ) { peer in
            try ClusterControlCertificateRotation(store: controlStore).publish(rotationUUID: rotationUUID, authenticatedWorker: peer)
        }
    }

    func issue(_ request: ClusterWorkerCertificateRotationRequest, from peer: ClusterCertificatePeer) throws -> ClusterWorkerEnrollmentCertificates {
        guard peer.identity == originalServer.localIdentity.certificateIdentity,
              peer.certificateSHA256 == oldServerSHA256,
              peer.authorityCertificateSHA256 == trust.authorities.first?.certificateSHA256,
              request.requests == requests else { throw Failure.unexpectedPeer }
        let encoded = try ControlPlaneCanonicalJSON.encode(request.requests)
        let json = try controlRotation.prepareControlRotation(
            nodeUUID: workerUUID, presentedSHA256: peer.certificateSHA256, rotationUUID: request.rotationUUID,
            requestsSHA256: ClusterEnrollmentToken.digest(encoded),
            now: ClusterEnrollmentToken.milliseconds(Date()), authorize: { scope in
                guard peer.identity.clusterID == ClusterID(uuid: scope.clusterUUID),
                      peer.identity.nodeID == ClusterNodeID(uuid: scope.nodeUUID),
                      peer.identity.generation.value == UInt64(exactly: scope.generation),
                      peer.authorityCertificateSHA256 == scope.authoritySHA256 else { throw Failure.unexpectedPeer }
            }, issue: { _ in try verifiedReplacement(replacement) }
        )
        return try JSONDecoder().decode(ClusterWorkerEnrollmentCertificates.self, from: Data(json.utf8))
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
            credentialGenerationAuthorizer: RotationLoopbackGenerationGate(peer: clientPeer.peer)
        )
    }

    func accept(on link: ClusterQUICLink, purpose: ClusterEnrolledLinkHandshake.Purpose) async throws {
        let session = try await acceptedSession(on: link, purpose: purpose)
        try await session.close()
    }

    func prepareAndStage(delivery: StageDelivery = .reply) async throws -> ClusterWorkerCertificateRotationRequest {
        try await withPeers(server: originalServer) { control, worker in
            async let serving: Void = servePreparation(on: worker, stage: delivery)
            let session = try await heartbeat(on: control)
            defer { session.cancel() }
            let request = try await session.prepareRotation(timeout: timeout)
            let certificates = try issue(request, from: session.worker)
            switch delivery {
            case .reply:
                try await session.stageRotation(certificates, rotationUUID: request.rotationUUID, timeout: timeout)
            case .dropAfterStage:
                do {
                    try await session.stageRotation(certificates, rotationUUID: request.rotationUUID, timeout: timeout)
                    XCTFail("The controller accepted a Stage acknowledgement that the worker dropped.")
                } catch {}
            }
            try await serving
            return request
        }
    }

    func servePreparation(on link: ClusterQUICLink, stage: StageDelivery?) async throws {
        let session = try await acceptedSession(on: link, purpose: .heartbeat)
        try await withQUICTimeout(timeout) {
            var streams = link.inboundStreams.makeAsyncIterator()
            let available = await streams.next()
            let prepareStream = try XCTUnwrap(available)
            defer { prepareStream.cancel() }
            let prepare = try await Self.readRequest(on: prepareStream, session: session)
            guard case .prepare = prepare.action else { throw Failure.unexpectedRequest }
            let timestamp = try ClusterEnrollmentToken.milliseconds(Date())
            let pending = try workerRotation.begin(now: timestamp, expectedMembershipEpoch: membershipEpoch) { record in
                XCTAssertEqual(record.membership.owner, originalOwner)
                return String(decoding: try ControlPlaneCanonicalJSON.encode(requests), as: UTF8.self)
            }
            try await Self.reply(.prepared(.init(rotationUUID: pending.id, requests: requests)), to: prepare, on: prepareStream)
            if let stage {
                let available = await streams.next()
                let stageStream = try XCTUnwrap(available)
                defer { stageStream.cancel() }
                let prepareStage = try await Self.readRequest(on: stageStream, session: session)
                guard case .stage(let id, let certificates) = prepareStage.action, id == pending.id else {
                    throw Failure.unexpectedRequest
                }
                XCTAssertEqual(try candidate(id).committed, false)
                try workerRotation.stage(id: id, now: timestamp, expectedMembershipEpoch: membershipEpoch) { record in
                    XCTAssertEqual(record.requestsJSON, String(decoding: try ControlPlaneCanonicalJSON.encode(requests), as: UTF8.self))
                    return try verifiedReplacement(certificates)
                } install: { _ in }
                if stage == .dropAfterStage {
                    XCTAssertEqual(try workerRotation.proof(id: id)?.promoted, false)
                    link.cancel()
                    return
                }
                try await Self.reply(.staged(id), to: prepareStage, on: stageStream)
            }
        }
        try await session.close()
    }

    func serveConfirmation(on link: ClusterQUICLink, rotationUUID: UUID, delivery: ConfirmationDelivery) async throws {
        let session = try await acceptedSession(on: link, purpose: .rotation)
        try await withQUICTimeout(timeout) {
            var streams = link.inboundStreams.makeAsyncIterator()
            let available = await streams.next()
            let stream = try XCTUnwrap(available)
            defer { stream.cancel() }
            let request = try await Self.readRequest(on: stream, session: session)
            guard case .confirm(let id) = request.action, id == rotationUUID else { throw Failure.unexpectedRequest }
            XCTAssertEqual(try candidate(id).committed, true, "Publish must be durable before the confirmation crosses the link")
            XCTAssertEqual(try membership.workerCredential().owner, originalOwner)
            if delivery == .dropBeforePromotion {
                link.cancel()
                return
            }
            let timestamp = try ClusterEnrollmentToken.milliseconds(Date())
            let verifiedControl = try await session.verifiedControlPeerAndHandoff(nowMilliseconds: UInt64(timestamp))
            try workerRotation.promote(id: id, now: timestamp, expectedMembershipEpoch: membershipEpoch) { active in
                guard verifiedControl.peer.identity.nodeID == ClusterNodeID(uuid: active.controlNodeUUID),
                      verifiedControl.peer.authorityCertificateSHA256 == active.authoritySHA256 else {
                    throw Failure.unexpectedPeer
                }
            } verifyInstalled: { _ in
                try verifiedReplacement(replacement)
            }
            if delivery == .dropAfterPromotion {
                link.cancel()
                return
            }
            try await Self.reply(.confirmed(id), to: request, on: stream)
        }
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

    func verifiedReplacement(
        _ certificates: ClusterWorkerEnrollmentCertificates
    ) throws -> ClusterCertificateRotationRepository.Certificates {
        guard certificates == replacement, certificates.authorityDER == trust.authorities.first?.certificateDER else {
            throw Failure.unexpectedPeer
        }
        let keys = try requests.validatedPublicKeys(clusterUUID: try XCTUnwrap(UUID(uuidString: trust.clusterID.rawValue)), nodeUUID: workerUUID)
        let verifier = try ClusterMutualTLSVerifier(trustBundle: trust)
        let timestamp = try ClusterEnrolledLinkHandshake.milliseconds()
        for (role, der, key) in [(ClusterCertificateRole.nodeAgentServer, certificates.nodeAgentServerDER, keys.server),
                                 (.nodeAgentClient, certificates.nodeAgentClientDER, keys.client)] {
            let identity = try ClusterCertificateIdentity(
                clusterID: trust.clusterID, nodeID: ClusterNodeID(uuid: workerUUID), role: role, generation: trust.activeGeneration
            )
            _ = try verifier.verify(peerCertificateDER: der, expectedIdentity: identity, nowMilliseconds: timestamp)
            guard try Certificate(derEncoded: Array(der)).publicKey == key else { throw Failure.unexpectedPeer }
        }
        return try .init(
            json: String(decoding: ControlPlaneCanonicalJSON.encode(certificates), as: UTF8.self),
            serverSHA256: newServerSHA256, clientSHA256: newClientSHA256, expiresAt: certificates.leafExpiresAtMilliseconds()
        )
    }

    private static func readRequest(on stream: ClusterQUICStream, session: ClusterLinkWorkerSession) async throws -> ClusterWorkerRotationWire.Request {
        guard try await stream.receiveFrame(maximumPayloadBytes: 1) == ClusterWorkerRotationWire.marker,
              let data = try await stream.receiveFrame(maximumPayloadBytes: 300 * 1_024),
              try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else { throw Failure.unexpectedRequest }
        let request = try JSONDecoder().decode(ClusterWorkerRotationWire.Request.self, from: data)
        guard try ControlPlaneCanonicalJSON.encode(request) == data else { throw Failure.unexpectedRequest }
        let linkOperationUUID = await session.authenticatedChallengeUUID
        try request.requireMatchingLink(XCTUnwrap(linkOperationUUID))
        return request
    }

    private static func reply(
        _ outcome: ClusterWorkerRotationWire.Outcome, to request: ClusterWorkerRotationWire.Request, on stream: ClusterQUICStream
    ) async throws {
        let reply = ClusterWorkerRotationWire.Reply(id: request.id, clusterOperationUUID: request.clusterOperationUUID, outcome: outcome)
        try await stream.sendFrame(
            ControlPlaneCanonicalJSON.encode(reply), maximumPayloadBytes: 300 * 1_024
        )
        try await stream.finishSending()
    }
}

private struct RotationLoopbackGenerationGate: ClusterSessionCredentialGenerationAuthorizing {
    let peer: ClusterCertificatePeer

    func permits(_ credential: ClusterSessionCredential, nowMilliseconds: UInt64) throws -> Bool {
        try credential == peer.sessionCredential()
            && peer.notValidBeforeMilliseconds <= nowMilliseconds && nowMilliseconds < peer.notValidAfterMilliseconds
    }
}

private struct RotationLoopbackCA {
    struct Leaf {
        let handle: ClusterCertificateIdentityHandle
        let key: Certificate.PrivateKey
        let expiry: Date
    }

    let cluster: ClusterID
    let generation: ClusterCertificateGeneration
    let authority: ClusterCertificateAuthority
    let certificate: Certificate
    let key: Certificate.PrivateKey

    init(cluster: ClusterID, generation: ClusterCertificateGeneration, now: Date) throws {
        let key = try Certificate.PrivateKey(Self.inMemoryKey())
        let name = try DistinguishedName { CommonName("Hostwright Loopback Rotation CA") }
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
        let subject = try DistinguishedName { CommonName("Hostwright Loopback Rotation \(role.rawValue)") }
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
            key: leafKey, expiry: try Certificate(derEncoded: Array(der)).notValidAfter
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
