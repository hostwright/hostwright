import Darwin
import Foundation
import Security
import XCTest
@testable import HostwrightCluster
@testable import HostwrightState

final class ClusterWorkerCertificateRotationTests: XCTestCase {
    func testRotationRecoversAcrossIsolatedKeychainAndSQLiteBoundaries() throws {
        try withFixture { fixture in
            let old = try fixture.membership.workerCredential()
            XCTAssertEqual(old.expiresAtMilliseconds, try ClusterEnrollmentToken.milliseconds(fixture.issuedAt.addingTimeInterval(7 * 86_400)))
            let rotation = fixture.worker()
            XCTAssertThrowsError(try rotation.request(now: fixture.issuedAt)) {
                XCTAssertEqual($0 as? ClusterCertificateRotationError, .notDue)
            }
            XCTAssertThrowsError(try rotation.request(expectedMembershipEpoch: old.membershipEpoch + 1, now: fixture.due))
            try fixture.failWorkerWrite(
                "request_write", before: "UPDATE OF requests_json ON cluster_worker_certificate_rotation"
            )
            XCTAssertThrowsError(try rotation.request(now: fixture.due))
            let owner = try fixture.workerStore.withValidatedConnection(readOnly: true) { connection in
                let raw = try XCTUnwrap(connection.query("SELECT rotation_uuid FROM cluster_worker_certificate_rotation").first?[0])
                return try XCTUnwrap(UUID(uuidString: raw))
            }
            let keys = ClusterCertificateKeychainStore(keychain: fixture.workerKeychain)
            let prepared = try keys.prepareWorkerCertificateRequests(
                clusterID: ClusterID(uuid: old.clusterUUID), nodeID: ClusterNodeID(uuid: old.nodeUUID),
                generation: ClusterCertificateGeneration(UInt64(old.generation)), owner: owner, createIfMissing: false
            )
            try fixture.allowWorkerWrite("request_write")
            let restarted = fixture.worker()
            let request = try restarted.request(now: fixture.due)
            XCTAssertEqual(request.rotationUUID, owner)
            XCTAssertEqual(try restarted.request(now: fixture.due), request)
            XCTAssertEqual(try request.requests.validatedPublicKeys(clusterUUID: old.clusterUUID, nodeUUID: old.nodeUUID).server,
                           try prepared.validatedPublicKeys(clusterUUID: old.clusterUUID, nodeUUID: old.nodeUUID).server)
            let next = try fixture.issue(request)
            XCTAssertEqual(try next.leafExpiresAtMilliseconds(), try ClusterEnrollmentToken.milliseconds(fixture.due.addingTimeInterval(7 * 86_400)))
            let control = try fixture.controlPeer(at: fixture.due)
            XCTAssertThrowsError(try restarted.stage(
                next, rotationUUID: request.rotationUUID, authenticatedControl: control,
                expectedMembershipEpoch: old.membershipEpoch + 1, now: fixture.due
            ))
            try fixture.failWorkerWrite(
                "cert_write", before: "UPDATE OF certificates_json ON cluster_worker_certificate_rotation"
            )
            XCTAssertThrowsError(try restarted.stage(next, rotationUUID: owner, authenticatedControl: control, now: fixture.due))
            XCTAssertNil(try fixture.worker().pendingProofIdentity(role: .nodeAgentServer, now: fixture.due))
            XCTAssertEqual(try fixture.membership.workerCredential(), old)
            try fixture.allowWorkerWrite("cert_write")
            try fixture.worker().stage(next, rotationUUID: owner, authenticatedControl: control, now: fixture.due)
            let proof = try fixture.publish(owner)
            XCTAssertFalse(proof.promoted)
            XCTAssertTrue(try fixture.worker().isAwaitingProof(credential: old, rotationUUID: owner))
            XCTAssertEqual(try fixture.membership.workerCredential(), old)

            let expired = fixture.issuedAt.addingTimeInterval(7 * 86_400 + 5)
            let activeControl = try fixture.controlPeer(at: expired)
            XCTAssertEqual(try fixture.worker().pendingProofIdentity(role: .nodeAgentServer, now: expired)?.rotationUUID, owner)
            try fixture.failWorkerWrite(
                "promotion_write", before: "UPDATE OF credential_owner_uuid ON cluster_membership"
            )
            XCTAssertThrowsError(try fixture.worker().confirm(rotationUUID: owner, authenticatedControl: activeControl, now: expired))
            XCTAssertEqual(try fixture.membership.workerCredential(), old)
            try fixture.allowWorkerWrite("promotion_write")

            try fixture.failWorkerWrite("retirement_write", before: "DELETE ON cluster_worker_credential_owners")
            XCTAssertThrowsError(try fixture.worker().confirm(rotationUUID: owner, authenticatedControl: activeControl, now: expired))
            let promoted = try fixture.membership.workerCredential()
            XCTAssertEqual(promoted.owner, owner)
            XCTAssertEqual(promoted.serverSHA256, proof.identity.credential.certificateSHA256)
            XCTAssertEqual(promoted.membershipEpoch, old.membershipEpoch)
            XCTAssertNil(try fixture.worker().pendingProofIdentity(role: .nodeAgentServer, now: expired))
            XCTAssertEqual(try fixture.worker().pendingProofIdentity(
                role: .nodeAgentServer, rotationUUID: owner, now: expired
            )?.promoted, true)
            XCTAssertNil(try fixture.worker().pendingProofIdentity(role: .nodeAgentServer, rotationUUID: old.owner, now: expired))
            try fixture.allowWorkerWrite("retirement_write")
            try fixture.worker().cleanupRetiredCredentials()
            try fixture.worker().confirm(rotationUUID: owner, authenticatedControl: activeControl, now: expired)
            try fixture.workerStore.withValidatedConnection(readOnly: true) { connection in
                XCTAssertEqual(try connection.query("SELECT owner_uuid FROM cluster_worker_credential_owners"),
                               [[owner.uuidString.lowercased()]])
            }
            XCTAssertThrowsError(try keys.prepareWorkerCertificateRequests(
                clusterID: ClusterID(uuid: old.clusterUUID), nodeID: ClusterNodeID(uuid: old.nodeUUID),
                generation: ClusterCertificateGeneration(UInt64(old.generation)), owner: old.owner, createIfMissing: false
            ))
        }
    }

    func testPublishedCandidateCanReceiveOnlyItsExactRemovalBeforePromotion() throws {
        try withFixture { fixture in
            let active = try fixture.membership.workerCredential()
            let request = try fixture.worker().request(now: fixture.due)
            let certificates = try fixture.issue(request)
            let control = try fixture.controlPeer(at: fixture.due)
            try fixture.worker().stage(certificates, rotationUUID: request.rotationUUID, authenticatedControl: control, now: fixture.due)
            _ = try fixture.publish(request.rotationUUID)
            let removals = ClusterWorkerRemovalRepository(store: fixture.controlStore)
            let authority = try XCTUnwrap(removals.controlAuthority())
            let intent = try removals.revokeWorker(active.nodeUUID, authority: authority, operationUUID: UUID(), now: fixture.due)
            XCTAssertEqual(intent.activeLeaves, intent.rotation?.leaves)
            XCTAssertEqual(intent.rotation?.id, request.rotationUUID)
            let changed = ClusterWorkerRemovalIntent(
                id: intent.id, clusterUUID: intent.clusterUUID, controlNodeUUID: intent.controlNodeUUID, workerUUID: intent.workerUUID,
                authorityGeneration: intent.authorityGeneration, authoritySHA256: intent.authoritySHA256, previousEpoch: intent.previousEpoch,
                revokedEpoch: intent.revokedEpoch, revokedAtMilliseconds: intent.revokedAtMilliseconds, activeLeaves: intent.activeLeaves,
                rotation: .init(id: UUID(), leaves: try XCTUnwrap(intent.activeLeaves))
            )
            let reset = ClusterWorkerReset(store: fixture.workerStore, keychain: fixture.workerKeychain)
            XCTAssertThrowsError(try reset.stageRemoval(changed, authenticatedControl: control, now: fixture.due)) {
                XCTAssertEqual($0 as? ClusterWorkerResetError, .removalAuthorityMismatch)
            }
            XCTAssertEqual(try fixture.membership.workerCredential(), active)
            let staged = try reset.stageRemoval(intent, authenticatedControl: control, now: fixture.due)
            XCTAssertEqual(staged.id, intent.id)
            XCTAssertEqual(try reset.stageRemoval(intent, authenticatedControl: control, now: fixture.due), staged)
            XCTAssertThrowsError(try fixture.worker().pendingProofIdentity(role: .nodeAgentServer, now: fixture.due))
            XCTAssertThrowsError(try fixture.worker().confirm(rotationUUID: request.rotationUUID, authenticatedControl: control, now: fixture.due))

            let journal = ClusterWorkerResetRepository(store: fixture.workerStore)
            let owners = try journal.credentialOwners(for: staged)
            XCTAssertEqual(Set(owners.map(\.id)), [active.owner, request.rotationUUID])
            let keychain = ClusterCertificateKeychainStore(keychain: fixture.workerKeychain)
            for owner in owners {
                try keychain.removeWorkerCredentialPair(
                    clusterID: ClusterID(uuid: active.clusterUUID), nodeID: ClusterNodeID(uuid: active.nodeUUID),
                    generation: ClusterCertificateGeneration(UInt64(owner.generation)), owner: owner.id
                )
                try journal.recordCredentialRemoval(owner, reset: staged)
            }
            try journal.finish(staged, now: fixture.due)
            try fixture.workerStore.withValidatedConnection(readOnly: true) { connection in
                XCTAssertTrue(try connection.query("SELECT 1 FROM cluster_worker_certificate_rotation").isEmpty)
                XCTAssertTrue(try connection.query("SELECT 1 FROM cluster_worker_credential_owners").isEmpty)
            }
        }
    }

    private func withFixture(_ exercise: (RotationFixture) throws -> Void) throws {
        var previousInteraction = DarwinBoolean(false)
        try requireKeychainSuccess(SecKeychainGetUserInteractionAllowed(&previousInteraction))
        try requireKeychainSuccess(SecKeychainSetUserInteractionAllowed(false))
        defer {
            XCTAssertEqual(SecKeychainSetUserInteractionAllowed(previousInteraction.boolValue), errSecSuccess)
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hostwright-worker-rotation-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let controlKeychain = try makeKeychain(root.appendingPathComponent("control.keychain-db"))
        defer { XCTAssertEqual(SecKeychainDelete(controlKeychain), errSecSuccess) }
        let workerKeychain = try makeKeychain(root.appendingPathComponent("worker.keychain-db"))
        defer { XCTAssertEqual(SecKeychainDelete(workerKeychain), errSecSuccess) }
        let controlStore = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        let workerStore = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        try controlStore.migrate()
        try workerStore.migrate()
        let issuedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let lifecycle = try ClusterCertificateLifecycle(
            metadataDirectory: ClusterCertificateLifecycle.controlMetadataDirectory(for: controlStore.configuration),
            keychain: controlKeychain
        )
        _ = try ClusterControlIdentityRepository(store: controlStore).initialize(
            productVersion: "0.0.3", hasPersistedCredentials: { false }, recover: { _, _ in nil }
        ) { cluster, control in
            let metadata = try lifecycle.bootstrap(
                clusterID: ClusterID(uuid: cluster), nodeID: ClusterNodeID(uuid: control),
                roles: [.nodeAgentClient], now: issuedAt
            )
            let authority = try XCTUnwrap(metadata.generations.first).authority.authority
            return try ClusterControlCertificate(
                clusterUUID: cluster, nodeUUID: control, generation: Int64(authority.generation.value), authorityDER: authority.certificateDER
            )
        }
        let enrollment = ClusterEnrollmentAuthority(store: controlStore, keychain: controlKeychain, clock: { issuedAt })
        let token = try enrollment.issue(nodeName: "rotation-worker", address: "127.0.0.1:8443")
        let installation = ClusterWorkerEnrollmentInstallation(store: workerStore, keychain: workerKeychain)
        let requests = try installation.prepare(for: token, now: issuedAt)
        let challenge = try enrollment.makeChallenge()
        let binding = try ClusterEnrollmentToken.newSecret()
        let context = try requests.proofContext(channelBinding: binding, challenge: challenge)
        let receipt = try enrollment.enrollWorkerWithReceipt(
            tokenID: token.invitation.tokenID, proof: token.proof(by: .worker, context: context, now: issuedAt),
            requests: requests, channelBinding: binding, challenge: challenge
        )
        let fixture = RotationFixture(
            controlStore: controlStore, workerStore: workerStore, workerKeychain: workerKeychain, controlKeychain: controlKeychain,
            lifecycle: lifecycle, token: token, originalCertificates: receipt.certificates, issuedAt: issuedAt
        )
        try installation.install(receipt, for: token, matching: requests, authenticatedControl: fixture.controlPeer(at: issuedAt), now: issuedAt)
        try exercise(fixture)
    }

    private func makeKeychain(_ url: URL) throws -> SecKeychain {
        let password = Data(UUID().uuidString.utf8)
        var created: SecKeychain?
        let status = url.path.withCString { path in
            password.withUnsafeBytes { bytes in
                SecKeychainCreate(path, UInt32(bytes.count), bytes.baseAddress, false, nil, &created)
            }
        }
        try requireKeychainSuccess(status)
        let keychain = try XCTUnwrap(created)
        let unlock = password.withUnsafeBytes { SecKeychainUnlock(keychain, UInt32($0.count), $0.baseAddress, true) }
        guard unlock == errSecSuccess else {
            XCTAssertEqual(SecKeychainDelete(keychain), errSecSuccess)
            throw ClusterCertificateLifecycleError.keychainFailure(unlock)
        }
        return keychain
    }

    private func requireKeychainSuccess(_ status: OSStatus) throws {
        guard status == errSecSuccess else { throw ClusterCertificateLifecycleError.keychainFailure(status) }
    }
}

private struct RotationFixture {
    let controlStore: SQLiteStateStore
    let workerStore: SQLiteStateStore
    let workerKeychain: SecKeychain
    let controlKeychain: SecKeychain
    let lifecycle: ClusterCertificateLifecycle
    let token: ClusterEnrollmentToken
    let originalCertificates: ClusterWorkerEnrollmentCertificates
    let issuedAt: Date

    var due: Date { issuedAt.addingTimeInterval(6 * 86_400) }
    var membership: ClusterWorkerMembershipRepository { .init(store: workerStore) }

    func worker() -> ClusterWorkerCertificateRotation {
        .init(store: SQLiteStateStore(configuration: workerStore.configuration), keychain: workerKeychain)
    }

    func controlPeer(at now: Date) throws -> ClusterCertificatePeer {
        try verified(lifecycle.identity(role: .nodeAgentClient, now: now), at: now)
    }

    func issue(_ request: ClusterWorkerCertificateRotationRequest) throws -> ClusterWorkerEnrollmentCertificates {
        let old = try ClusterWorkerEnrollmentInstallation(store: workerStore, keychain: workerKeychain)
            .activeIdentity(role: .nodeAgentServer, now: due)
        return try ClusterControlCertificateRotation(store: controlStore, keychain: controlKeychain)
            .issue(request, authenticatedWorker: verified(old, at: due), now: due)
    }

    func publish(_ rotation: UUID) throws -> ClusterWorkerCertificateRotation.ProofIdentity {
        let proof = try XCTUnwrap(worker().pendingProofIdentity(role: .nodeAgentServer, rotationUUID: rotation, now: due))
        let control = ClusterControlCertificateRotation(store: controlStore, keychain: controlKeychain)
        let peer = try verified(proof.identity, at: due)
        try control.authorizeProof(rotationUUID: rotation, authenticatedWorker: peer, now: due)
        try control.publish(rotationUUID: rotation, authenticatedWorker: peer, now: due)
        return proof
    }

    func failWorkerWrite(_ name: String, before operation: String) throws {
        try workerStore.withValidatedConnection {
            try $0.run("CREATE TRIGGER \(name) BEFORE \(operation) BEGIN SELECT RAISE(ABORT, 'interrupted'); END")
        }
    }

    func allowWorkerWrite(_ name: String) throws {
        try workerStore.withValidatedConnection { try $0.run("DROP TRIGGER \(name)") }
    }

    private func verified(_ handle: ClusterCertificateIdentityHandle, at now: Date) throws -> ClusterCertificatePeer {
        try token.pinnedVerifier(authorityDER: originalCertificates.authorityDER).verify(
            peerCertificateDER: handle.credential.certificateDER, expectedIdentity: handle.credential.identity,
            nowMilliseconds: UInt64(ClusterEnrollmentToken.milliseconds(now))
        )
    }
}
