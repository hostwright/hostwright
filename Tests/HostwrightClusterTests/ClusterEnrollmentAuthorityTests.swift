import Darwin
import Dispatch
import Foundation
import HostwrightSecrets
import Security
import Synchronization
import XCTest
import X509

@testable import HostwrightCluster
@testable import HostwrightState

final class ClusterEnrollmentAuthorityTests: XCTestCase {
    func testRemovedEnrollmentReplayCannotRecreateWorkerKeychainOwner() throws {
        try withEnrollmentFixture { fixture in
            let workerStore = SQLiteStateStore(path: fixture.root.appendingPathComponent("worker-state.sqlite").path)
            try workerStore.migrate()
            let authority = fixture.authority()
            let installation = ClusterWorkerEnrollmentInstallation(store: workerStore, keychain: fixture.workerKeychain)
            let token = try authority.issue(nodeName: "removed-worker", address: "removed-worker.local:4443")
            let invitation = token.invitation
            let requests = try installation.prepare(for: token, now: fixture.issuedAt)
            let challenge = try authority.makeChallenge()
            let binding = try ClusterEnrollmentToken.newSecret()
            let context = try requests.proofContext(channelBinding: binding, challenge: challenge)
            let proof = try token.proof(by: .worker, context: context, now: fixture.issuedAt)
            let receipt = try authority.enrollWorkerWithReceipt(
                tokenID: invitation.tokenID, proof: proof, requests: requests, channelBinding: binding, challenge: challenge
            )
            let controlIdentity = try authority.controlClientIdentity()
            let control = try token.pinnedVerifier(authorityDER: receipt.certificates.authorityDER).verify(
                peerCertificateDER: controlIdentity.credential.certificateDER,
                expectedIdentity: token.certificateIdentity(node: invitation.controlNodeUUID, role: .nodeAgentClient),
                nowMilliseconds: UInt64(ClusterEnrollmentToken.milliseconds(fixture.issuedAt))
            )
            try installation.install(receipt, for: token, matching: requests, authenticatedControl: control, now: fixture.issuedAt)

            let removals = ClusterWorkerRemovalRepository(store: fixture.store)
            let controlAuthority = try XCTUnwrap(removals.controlAuthority())
            let intent = try removals.revokeWorker(invitation.workerNodeUUID, authority: controlAuthority,
                                                  operationUUID: UUID(), now: fixture.issuedAt)
            let reset = try ClusterWorkerReset(store: workerStore, keychain: fixture.workerKeychain)
                .stageRemoval(intent, authenticatedControl: control, now: fixture.issuedAt)
            let journal = ClusterWorkerResetRepository(store: workerStore)
            XCTAssertNotNil(reset.removalProofSHA256)
            let keychain = ClusterCertificateKeychainStore(keychain: fixture.workerKeychain)
            let owners = try journal.credentialOwners(for: reset)
            XCTAssertEqual(owners.map(\.id), [invitation.tokenID])
            for owner in owners {
                try keychain.removeWorkerCredentialPair(
                    clusterID: ClusterID(uuid: invitation.clusterUUID), nodeID: ClusterNodeID(uuid: invitation.workerNodeUUID),
                    generation: ClusterCertificateGeneration(UInt64(owner.generation)), owner: owner.id
                )
                try journal.recordCredentialRemoval(owner, reset: reset)
            }
            try journal.finish(reset)
            XCTAssertEqual(try journal.status()?.completed, true)

            XCTAssertThrowsError(try installation.prepare(for: token, now: fixture.issuedAt)) {
                XCTAssertEqual($0 as? ClusterWorkerCredentialError, .invalidAuthority)
            }
            XCTAssertThrowsError(try installation.install(
                receipt, for: token, matching: requests, authenticatedControl: control, now: fixture.issuedAt
            )) {
                XCTAssertEqual($0 as? ClusterWorkerCredentialError, .invalidAuthority)
            }
            XCTAssertThrowsError(try keychain.prepareWorkerCertificateRequests(for: token, createIfMissing: false))
            try workerStore.withValidatedConnection(readOnly: true) { connection in
                XCTAssertTrue(try connection.query("SELECT 1 FROM cluster_worker_credential_owners").isEmpty)
            }

            let fresh = try authority.issue(nodeName: "fresh-worker", address: "fresh-worker.local:4443")
            XCTAssertEqual(fresh.invitation.clusterUUID, invitation.clusterUUID)
            XCTAssertNotEqual(fresh.invitation.workerNodeUUID, invitation.workerNodeUUID)
            let freshKeys = try installation.prepare(for: fresh, now: fixture.issuedAt).validatedPublicKeys(for: fresh.invitation)
            XCTAssertNotEqual(freshKeys.server, try requests.validatedPublicKeys(for: invitation).server)
            try workerStore.withValidatedConnection(readOnly: true) { connection in
                XCTAssertEqual(try connection.query("SELECT owner_uuid, node_uuid FROM cluster_worker_credential_owners"), [[
                    fresh.invitation.tokenID.uuidString.lowercased(), fresh.invitation.workerNodeUUID.uuidString.lowercased()
                ]])
            }
        }
    }

    func testRestartRedeemsOnlyBoundProofAndSignsSeparateKeychainWorkerKeys() throws {
        try withNoninteractiveEnrollmentFixture { fixture in
            let token = try fixture.authority().issue(nodeName: "Worker-A", address: "Worker-A.local:04443")
            XCTAssertEqual(token.invitation.nodeName, "worker-a")
            XCTAssertEqual(token.invitation.nodeAddress, "worker-a.local:4443")
            XCTAssertEqual(token.invitation.expiresAtMilliseconds - token.invitation.issuedAtMilliseconds, 900_000)
            XCTAssertEqual(String(reflecting: token), "[cluster enrollment token]")
            XCTAssertTrue(Mirror(reflecting: token).children.isEmpty)

            let secretStore = MacOSKeychainSecretStore(keychain: fixture.controlKeychain)
            let reference = try fixture.reference(for: token)
            let metadata = try secretStore.check(reference: reference)
            XCTAssertEqual(metadata.itemID, token.invitation.tokenID)
            XCTAssertEqual(metadata.accessibility, .whenUnlockedThisDeviceOnly)
            XCTAssertFalse(metadata.synchronizable)
            XCTAssertThrowsError(try MacOSKeychainSecretStore(keychain: fixture.workerKeychain).check(reference: reference))
            let persisted = try fixture.repository.available(
                tokenID: token.invitation.tokenID, nowMilliseconds: token.invitation.issuedAtMilliseconds
            )
            XCTAssertEqual(persisted.invitation, token.invitation)
            let storedSecret = try XCTUnwrap(Data(base64Encoded: secretStore.readString(reference: reference)))
            XCTAssertTrue(ClusterEnrollmentToken.digest(storedSecret) == persisted.secretSHA256)

            let resumed = fixture.issuedAt.addingTimeInterval(30)
            let received = try ClusterEnrollmentToken(
                standardInput: Data((token.exportForOperator() + "\n").utf8), now: resumed
            )
            let requests = try fixture.workerRequests(for: received)
            let authority = fixture.authority(at: resumed)
            let challenge = try authority.makeChallenge()
            let binding = try ClusterEnrollmentToken.newSecret()
            let context = try requests.proofContext(channelBinding: binding, challenge: challenge)
            let controlProof = try authority.controlProof(
                tokenID: token.invitation.tokenID, requests: requests, channelBinding: binding, challenge: challenge
            )
            try received.verify(proof: controlProof, by: .control, context: context, now: resumed)
            let workerProof = try received.proof(by: .worker, context: context, now: resumed)

            let differentBinding = try ClusterEnrollmentToken.newSecret()
            XCTAssertThrowsError(try authority.enrollWorkerWithReceipt(
                tokenID: token.invitation.tokenID, proof: workerProof, requests: requests,
                channelBinding: differentBinding, challenge: challenge
            )) { XCTAssertEqual($0 as? ClusterEnrollmentError, .invalidProof) }

            let swappedRoles = try ClusterWorkerCertificateRequests(
                nodeAgentServerDER: requests.nodeAgentClientDER,
                nodeAgentClientDER: requests.nodeAgentServerDER
            )
            let swappedProof = try received.proof(
                by: .worker, context: swappedRoles.proofContext(channelBinding: binding, challenge: challenge), now: resumed
            )
            XCTAssertThrowsError(try authority.enrollWorkerWithReceipt(
                tokenID: token.invitation.tokenID, proof: swappedProof, requests: swappedRoles,
                channelBinding: binding, challenge: challenge
            )) { XCTAssertEqual($0 as? ClusterEnrollmentError, .invalidCertificateRequest) }

            let enrolled = try authority.enrollWorkerWithReceipt(
                tokenID: token.invitation.tokenID, proof: workerProof, requests: requests,
                channelBinding: binding, challenge: challenge
            )
            XCTAssertEqual(enrolled.membershipEpoch, 2)
            try enrolled.certificates.verify(for: received, matching: requests, now: resumed)
            try fixture.assertCommitted(enrolled, token: token)
            XCTAssertThrowsError(try secretStore.check(reference: reference))
            XCTAssertThrowsError(try authority.enrollWorkerWithReceipt(
                tokenID: token.invitation.tokenID, proof: workerProof, requests: requests,
                channelBinding: binding, challenge: challenge
            )) { XCTAssertEqual($0 as? ClusterEnrollmentStateError, .unavailableInvitation) }
        }
    }

    func testConcurrentRedemptionCommitsOneWorkerAndOneReceipt() throws {
        try withEnrollmentFixture { fixture in
            let token = try fixture.authority().issue(nodeName: "worker-race", address: "127.0.0.1:4443")
            let requests = try fixture.workerRequests(for: token)
            let authority = fixture.authority()
            let challenge = try authority.makeChallenge()
            let binding = try ClusterEnrollmentToken.newSecret()
            let proof = try token.proof(
                by: .worker, context: requests.proofContext(channelBinding: binding, challenge: challenge), now: fixture.issuedAt
            )
            let store = fixture.store
            let results = Mutex<[Result<ClusterWorkerEnrollmentReceipt, Error>]>([])
            DispatchQueue.concurrentPerform(iterations: 2) { _ in
                let result = Result {
                    try StateUpgradeService(store: store).withBoundedStateAccessWait(lockWaitMilliseconds: 5_000) {
                        try authority.enrollWorkerWithReceipt(
                            tokenID: token.invitation.tokenID, proof: proof, requests: requests,
                            channelBinding: binding, challenge: challenge
                        )
                    }
                }
                results.withLock { $0.append(result) }
            }
            let outcomes = results.withLock { $0 }
            let receipts = outcomes.compactMap { try? $0.get() }
            XCTAssertEqual(receipts.count, 1)
            let rejection = outcomes.compactMap { result -> (any Error)? in
                if case .failure(let error) = result { return error }
                return nil
            }
            XCTAssertEqual(rejection.count, 1)
            XCTAssertTrue(rejection.first as? ClusterEnrollmentStateError == .unavailableInvitation
                || rejection.first as? ClusterEnrollmentError == .missingSecret)
            try fixture.assertCommitted(try XCTUnwrap(receipts.first), token: token)
        }
    }

    func testExpiredInvitationRefusesAtDeadlineAndDeletesOnlyItsKeychainItem() throws {
        try withNoninteractiveEnrollmentFixture { fixture in
            let token = try fixture.authority().issue(nodeName: "worker-deadline", address: "[::1]:4443")
            XCTAssertThrowsError(try fixture.authority().issue(nodeName: "WORKER-DEADLINE", address: "127.0.0.1:5555")) {
                XCTAssertEqual($0 as? ClusterEnrollmentStateError, .unavailableName)
            }
            let expiry = Date(timeIntervalSince1970: Double(token.invitation.expiresAtMilliseconds) / 1_000)
            let expiredAuthority = fixture.authority(at: expiry)
            let requests = try fixture.workerRequests(for: token)
            let proofContext = try requests.proofContext(
                channelBinding: ClusterEnrollmentToken.newSecret(), challenge: expiredAuthority.makeChallenge()
            )
            XCTAssertThrowsError(try token.proof(by: .worker, context: proofContext, now: expiry)) {
                XCTAssertEqual($0 as? ClusterEnrollmentError, .expired)
            }
            XCTAssertThrowsError(try expiredAuthority.controlProof(
                tokenID: token.invitation.tokenID, requests: requests,
                channelBinding: ClusterEnrollmentToken.newSecret(), challenge: expiredAuthority.makeChallenge()
            )) { XCTAssertEqual($0 as? ClusterEnrollmentStateError, .unavailableInvitation) }
            let secretStore = MacOSKeychainSecretStore(keychain: fixture.controlKeychain)
            let other = try fixture.authority(at: fixture.issuedAt.addingTimeInterval(1))
                .issue(nodeName: "worker-still-current", address: "127.0.0.1:4443")
            let originalReference = try fixture.reference(for: token)
            try expiredAuthority.pruneExpired()
            XCTAssertThrowsError(try secretStore.check(reference: originalReference))
            XCTAssertNoThrow(try secretStore.check(reference: fixture.reference(for: other)))
            let replacement = try expiredAuthority.issue(nodeName: token.invitation.nodeName, address: token.invitation.nodeAddress)
            XCTAssertNotEqual(replacement.invitation.tokenID, token.invitation.tokenID)
            XCTAssertNotEqual(replacement.invitation.workerNodeUUID, token.invitation.workerNodeUUID)
        }
    }

    func testWithdrawalDeletesOnlyTheUnusedInvitationAndItsKeychainItem() throws {
        try withEnrollmentFixture { fixture in
            let authority = fixture.authority()
            let withdrawn = try authority.issue(nodeName: "worker-withdraw", address: "worker.local:8443")
            let retained = try authority.issue(nodeName: "worker-retain", address: "worker.local:8443")
            try authority.withdraw(withdrawn.invitation)
            try authority.withdraw(withdrawn.invitation)
            let secrets = MacOSKeychainSecretStore(keychain: fixture.controlKeychain)
            XCTAssertThrowsError(try secrets.check(reference: fixture.reference(for: withdrawn)))
            XCTAssertNoThrow(try secrets.check(reference: fixture.reference(for: retained)))
            try fixture.store.withValidatedConnection(readOnly: true) { connection in
                XCTAssertEqual(try connection.query("SELECT node_name FROM cluster_join_tokens"), [["worker-retain"]])
            }
            let replacement = try authority.issue(nodeName: "worker-withdraw", address: "worker.local:8443")
            XCTAssertNotEqual(replacement.invitation.tokenID, withdrawn.invitation.tokenID)
        }
    }

    func testEnrollmentThatReachesDeadlineBeforeCommitKeepsRosterAndEpochUnchanged() throws {
        try withEnrollmentFixture { fixture in
            let token = try fixture.authority().issue(nodeName: "worker-late-commit", address: "127.0.0.1:4443")
            let requests = try fixture.workerRequests(for: token)
            let nearExpiry = Date(timeIntervalSince1970: Double(token.invitation.expiresAtMilliseconds - 100) / 1_000)
            let expiry = Date(timeIntervalSince1970: Double(token.invitation.expiresAtMilliseconds) / 1_000)
            let clockReads = Mutex(0)
            let authority = ClusterEnrollmentAuthority(store: fixture.store, keychain: fixture.controlKeychain) {
                clockReads.withLock {
                    $0 += 1
                    return $0 < 5 ? nearExpiry : expiry
                }
            }
            let challenge = try authority.makeChallenge()
            let binding = try ClusterEnrollmentToken.newSecret()
            let proof = try token.proof(
                by: .worker, context: requests.proofContext(channelBinding: binding, challenge: challenge), now: nearExpiry
            )
            XCTAssertThrowsError(try authority.enrollWorkerWithReceipt(
                tokenID: token.invitation.tokenID, proof: proof, requests: requests,
                channelBinding: binding, challenge: challenge
            )) { XCTAssertEqual($0 as? ClusterEnrollmentStateError, .unavailableInvitation) }
            try fixture.store.withValidatedConnection(readOnly: true) { connection in
                XCTAssertEqual(try connection.query("SELECT membership_epoch FROM cluster_identity"), [["1"]])
                XCTAssertTrue(try connection.query("SELECT 1 FROM cluster_nodes WHERE role = 'worker'").isEmpty)
                XCTAssertTrue(try connection.query("SELECT 1 FROM cluster_enrollment_public_receipts").isEmpty)
                XCTAssertEqual(try connection.query("SELECT used_at_ms FROM cluster_join_tokens"), [[nil]])
            }
        }
    }
}

final class ClusterControlCertificateRotationTests: XCTestCase {
    func testPendingIssueAndPublicationRecoverWithExactKeysAndRosterPins() throws {
        try withEnrollmentFixture { fixture in
            let original = try enrollWorker(fixture)
            let due = fixture.issuedAt.addingTimeInterval(6 * 24 * 60 * 60)
            let timestamp = try ClusterEnrollmentToken.milliseconds(due)
            let authority = ClusterControlCertificateRotation(store: fixture.store, keychain: fixture.controlKeychain)
            let repository = ClusterCertificateRotationRepository(store: fixture.store)
            let oldPeer = try verifyWorker(
                original.receipt.certificates.nodeAgentServerDER, key: original.serverKey,
                token: original.token, authorityDER: original.receipt.certificates.authorityDER, at: due
            )
            let worker = original.token.invitation.workerNodeUUID
            let keys = try prepareRotationKeys(fixture, token: original.token)
            let request = ClusterWorkerCertificateRotationRequest(rotationUUID: UUID(), requests: keys.requests)
            let pending = try authority.issue(request, authenticatedWorker: oldPeer, now: due)
            let reopened = ClusterControlCertificateRotation(
                store: SQLiteStateStore(configuration: fixture.store.configuration), keychain: fixture.controlKeychain
            )
            XCTAssertEqual(try reopened.issue(request, authenticatedWorker: oldPeer, now: due), pending)
            let conflict = ClusterWorkerCertificateRotationRequest(rotationUUID: request.rotationUUID, requests: original.requests)
            XCTAssertThrowsError(try reopened.issue(conflict, authenticatedWorker: oldPeer, now: due)) {
                XCTAssertEqual($0 as? ClusterCertificateRotationError, .conflictingRequest)
            }

            let staged = try repository.controlRotationCandidate(
                nodeUUID: worker, rotationUUID: request.rotationUUID, nowMilliseconds: timestamp
            )
            XCTAssertFalse(staged.committed)
            XCTAssertEqual(staged.expiresAtMilliseconds - timestamp, 7 * 24 * 60 * 60 * 1_000)
            XCTAssertEqual(try repository.enrolledWorkerServer(nodeUUID: worker, nowMilliseconds: timestamp).fingerprint,
                           oldPeer.certificateSHA256)
            let nextPeer = try verifyWorker(
                pending.nodeAgentServerDER, key: keys.serverKey,
                token: original.token, authorityDER: pending.authorityDER, at: due
            )
            XCTAssertEqual(nextPeer.certificateSHA256, staged.serverSHA256)
            XCTAssertNotEqual(nextPeer.certificateSHA256, oldPeer.certificateSHA256)
            XCTAssertThrowsError(try reopened.authorizeProof(rotationUUID: request.rotationUUID, authenticatedWorker: oldPeer, now: due)) {
                XCTAssertEqual($0 as? ClusterCertificateRotationError, .unavailable)
            }
            XCTAssertThrowsError(try reopened.publish(rotationUUID: UUID(), authenticatedWorker: nextPeer, now: due))
            try reopened.authorizeProof(rotationUUID: request.rotationUUID, authenticatedWorker: nextPeer, now: due)

            try fixture.store.withValidatedConnection { connection in
                try connection.run("""
                    CREATE TRIGGER abort_rotation_publication
                    BEFORE UPDATE OF committed ON cluster_control_certificate_rotations
                    BEGIN SELECT RAISE(ABORT, 'rotation publication interrupted'); END
                    """)
            }
            XCTAssertThrowsError(try reopened.publish(
                rotationUUID: request.rotationUUID, authenticatedWorker: nextPeer, now: due
            )) {
                XCTAssertTrue(String(describing: $0).contains("rotation publication interrupted"))
            }
            XCTAssertEqual(try repository.enrolledWorkerServer(nodeUUID: worker, nowMilliseconds: timestamp).fingerprint,
                           oldPeer.certificateSHA256)
            XCTAssertFalse(try repository.controlRotationCandidate(nodeUUID: worker, nowMilliseconds: timestamp).committed)
            try fixture.store.withValidatedConnection { connection in
                try connection.run("DROP TRIGGER abort_rotation_publication")
            }

            let recovered = ClusterControlCertificateRotation(store: fixture.store, keychain: fixture.controlKeychain)
            try recovered.publish(rotationUUID: request.rotationUUID, authenticatedWorker: nextPeer, now: due)
            try recovered.publish(rotationUUID: request.rotationUUID, authenticatedWorker: nextPeer, now: due)
            XCTAssertTrue(try repository.controlRotationCandidate(nodeUUID: worker, nowMilliseconds: timestamp).committed)
            XCTAssertEqual(try repository.enrolledWorkerServer(nodeUUID: worker, nowMilliseconds: timestamp).fingerprint,
                           nextPeer.certificateSHA256)
            XCTAssertThrowsError(try recovered.publish(rotationUUID: request.rotationUUID, authenticatedWorker: oldPeer, now: due))
            try fixture.store.withValidatedConnection(readOnly: true) { connection in
                XCTAssertEqual(try connection.query("SELECT membership_epoch FROM cluster_identity"), [["2"]])
                XCTAssertEqual(try connection.query("""
                    SELECT server_certificate_sha256, client_certificate_sha256
                    FROM cluster_nodes WHERE node_uuid = ?
                    """, bindings: [.text(worker.uuidString.lowercased())]), [[
                        nextPeer.certificateSHA256, ClusterEnrollmentToken.digest(pending.nodeAgentClientDER)
                    ]])
            }
        }
    }

    func testRotationRefusesEarlyIssuanceAndRevocationFencesAStagedProof() throws {
        try withEnrollmentFixture { fixture in
            let original = try enrollWorker(fixture)
            let keys = try prepareRotationKeys(fixture, token: original.token)
            let request = ClusterWorkerCertificateRotationRequest(rotationUUID: UUID(), requests: keys.requests)
            let authority = ClusterControlCertificateRotation(store: fixture.store, keychain: fixture.controlKeychain)
            let oldPeer = try verifyWorker(
                original.receipt.certificates.nodeAgentServerDER, key: original.serverKey,
                token: original.token, authorityDER: original.receipt.certificates.authorityDER, at: fixture.issuedAt
            )
            XCTAssertThrowsError(try authority.issue(request, authenticatedWorker: oldPeer, now: fixture.issuedAt)) {
                XCTAssertEqual($0 as? ClusterCertificateRotationError, .notDue)
            }
            let due = fixture.issuedAt.addingTimeInterval(6 * 24 * 60 * 60)
            let staged = try authority.issue(request, authenticatedWorker: oldPeer, now: due)
            let nextPeer = try verifyWorker(
                staged.nodeAgentServerDER, key: keys.serverKey,
                token: original.token, authorityDER: staged.authorityDER, at: due
            )
            let revokedAt = try ClusterEnrollmentToken.milliseconds(due)
            try fixture.store.withValidatedConnection { connection in
                try connection.run("""
                    UPDATE cluster_nodes SET revoked_at_ms = ?
                    WHERE node_uuid = ?
                    """, bindings: [.int64(revokedAt), .text(original.token.invitation.workerNodeUUID.uuidString.lowercased())])
            }
            XCTAssertThrowsError(try authority.authorizeProof(
                rotationUUID: request.rotationUUID, authenticatedWorker: nextPeer, now: due
            )) { XCTAssertEqual($0 as? ClusterCertificateRotationError, .unavailable) }
            XCTAssertThrowsError(try authority.publish(rotationUUID: request.rotationUUID, authenticatedWorker: nextPeer, now: due)) {
                XCTAssertEqual($0 as? ClusterCertificateRotationError, .unavailable)
            }
            try fixture.store.withValidatedConnection(readOnly: true) { connection in
                XCTAssertEqual(try connection.query(
                    "SELECT server_certificate_sha256 FROM cluster_nodes WHERE role = 'worker'"
                ), [[oldPeer.certificateSHA256]])
                XCTAssertEqual(try connection.query(
                    "SELECT committed FROM cluster_control_certificate_rotations"
                ), [["0"]])
            }
        }
    }

    func testAnIssuedReplacementCanRecoverAfterTheOldTransportLeafExpires() throws {
        try withEnrollmentFixture { fixture in
            let original = try enrollWorker(fixture)
            let due = fixture.issuedAt.addingTimeInterval(6 * 24 * 60 * 60)
            let worker = original.token.invitation.workerNodeUUID
            let oldPeer = try verifyWorker(
                original.receipt.certificates.nodeAgentServerDER, key: original.serverKey,
                token: original.token, authorityDER: original.receipt.certificates.authorityDER, at: due
            )
            let rotation = ClusterControlCertificateRotation(store: fixture.store, keychain: fixture.controlKeychain)
            let keys = try prepareRotationKeys(fixture, token: original.token)
            let request = ClusterWorkerCertificateRotationRequest(rotationUUID: UUID(), requests: keys.requests)
            let certificates = try rotation.issue(request, authenticatedWorker: oldPeer, now: due)

            let resumed = Date(timeIntervalSince1970: Double(oldPeer.notValidAfterMilliseconds + 1_000) / 1_000)
            let now = try ClusterEnrollmentToken.milliseconds(resumed)
            let repository = ClusterCertificateRotationRepository(store: fixture.store)
            XCTAssertThrowsError(try repository.enrolledWorkerServer(nodeUUID: worker, nowMilliseconds: now))
            let staged = try repository.controlRotationCandidate(nodeUUID: worker, nowMilliseconds: now)
            let targets = try ClusterWorkerEndpointRepository(store: fixture.store).activeEndpoints(
                generation: staged.scope.generation, after: nil, limit: 8, now: resumed
            )
            XCTAssertEqual(targets.map(\.nodeUUID), [worker])

            let nextPeer = try verifyWorker(
                certificates.nodeAgentServerDER, key: keys.serverKey,
                token: original.token, authorityDER: certificates.authorityDER, at: resumed
            )
            try rotation.publish(rotationUUID: request.rotationUUID, authenticatedWorker: nextPeer, now: resumed)
            XCTAssertEqual(try repository.enrolledWorkerServer(nodeUUID: worker, nowMilliseconds: now).fingerprint,
                           nextPeer.certificateSHA256)
        }
    }

    private func enrollWorker(
        _ fixture: EnrollmentFixture
    ) throws -> (token: ClusterEnrollmentToken, requests: ClusterWorkerCertificateRequests,
                 receipt: ClusterWorkerEnrollmentReceipt, serverKey: SecKey) {
        let authority = fixture.authority()
        let token = try authority.issue(nodeName: "worker-rotate", address: "worker.local:8443")
        let requests = try fixture.workerRequests(for: token)
        let challenge = try authority.makeChallenge()
        let binding = try ClusterEnrollmentToken.newSecret()
        let proof = try token.proof(
            by: .worker, context: requests.proofContext(channelBinding: binding, challenge: challenge), now: fixture.issuedAt
        )
        let receipt = try authority.enrollWorkerWithReceipt(
            tokenID: token.invitation.tokenID, proof: proof, requests: requests, channelBinding: binding, challenge: challenge
        )
        let lifecycle = try ClusterCertificateLifecycle(
            metadataDirectory: fixture.root.appendingPathComponent("worker-keys"), keychain: fixture.workerKeychain
        )
        let handle = try lifecycle.identity(role: .nodeAgentServer, now: fixture.issuedAt)
        var key: SecKey?
        XCTAssertEqual(SecIdentityCopyPrivateKey(handle.identity, &key), errSecSuccess)
        return (token, requests, receipt, try XCTUnwrap(key))
    }

    private func prepareRotationKeys(
        _ fixture: EnrollmentFixture, token: ClusterEnrollmentToken
    ) throws -> (requests: ClusterWorkerCertificateRequests, serverKey: SecKey) {
        func request(_ role: ClusterCertificateRole) throws -> (Data, SecKey) {
            let attributes: [CFString: Any] = [
                kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
                kSecAttrKeySizeInBits: 256,
                kSecAttrIsSensitive: true,
                kSecAttrIsExtractable: false,
                kSecUseKeychain: fixture.workerKeychain,
                kSecPrivateKeyAttrs: [
                    kSecAttrIsPermanent: true,
                    kSecAttrIsSensitive: true,
                    kSecAttrIsExtractable: false,
                    kSecAttrApplicationTag: Data(UUID().uuidString.utf8)
                ]
            ]
            let key = try XCTUnwrap(SecKeyCreateRandomKey(attributes as CFDictionary, nil))
            XCTAssertNil(SecKeyCopyExternalRepresentation(key, nil))
            let csr = try ClusterWorkerCertificateRequests.makeRequest(
                privateKey: Certificate.PrivateKey(key),
                clusterID: ClusterID(uuid: token.invitation.clusterUUID),
                nodeID: ClusterNodeID(uuid: token.invitation.workerNodeUUID),
                role: role
            )
            return (csr, key)
        }
        let (server, key) = try request(.nodeAgentServer)
        let (client, _) = try request(.nodeAgentClient)
        return (try ClusterWorkerCertificateRequests(nodeAgentServerDER: server, nodeAgentClientDER: client), key)
    }

    private func verifyWorker(
        _ certificateDER: Data, key: SecKey, token: ClusterEnrollmentToken, authorityDER: Data, at date: Date
    ) throws -> ClusterCertificatePeer {
        let challenge = try ClusterEnrollmentToken.newSecret()
        let signature = try XCTUnwrap(SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, challenge as CFData, nil))
        let certificate = try XCTUnwrap(SecCertificateCreateWithData(nil, certificateDER as CFData))
        let publicKey = try XCTUnwrap(SecCertificateCopyKey(certificate))
        XCTAssertTrue(SecKeyVerifySignature(publicKey, .ecdsaSignatureMessageX962SHA256, challenge as CFData, signature, nil))
        return try token.pinnedVerifier(authorityDER: authorityDER).verify(
            peerCertificateDER: certificateDER,
            expectedIdentity: token.certificateIdentity(node: token.invitation.workerNodeUUID, role: .nodeAgentServer),
            nowMilliseconds: UInt64(ClusterEnrollmentToken.milliseconds(date))
        )
    }
}

private struct EnrollmentFixture {
    let root: URL
    let store: SQLiteStateStore
    let issuedAt: Date
    let controlKeychain: SecKeychain
    let workerKeychain: SecKeychain

    var repository: ClusterEnrollmentRepository { ClusterEnrollmentRepository(store: store) }

    func authority(at time: Date? = nil) -> ClusterEnrollmentAuthority {
        let now = time ?? issuedAt
        return ClusterEnrollmentAuthority(store: store, keychain: controlKeychain, clock: { now })
    }

    func reference(for token: ClusterEnrollmentToken) throws -> HostwrightSecretReference {
        try HostwrightSecretReference(
            service: "dev.hostwright.cluster.enrollment." + ClusterEnrollmentToken.digest(Data(store.path.utf8)),
            account: token.invitation.tokenID.uuidString.lowercased()
        )
    }

    func workerRequests(for token: ClusterEnrollmentToken) throws -> ClusterWorkerCertificateRequests {
        let lifecycle = try ClusterCertificateLifecycle(
            metadataDirectory: root.appendingPathComponent("worker-keys"), keychain: workerKeychain
        )
        let cluster = ClusterID(uuid: token.invitation.clusterUUID)
        let node = ClusterNodeID(uuid: token.invitation.workerNodeUUID)
        _ = try lifecycle.bootstrap(
            clusterID: cluster, nodeID: node, roles: [.nodeAgentServer, .nodeAgentClient], now: issuedAt
        )
        func request(_ role: ClusterCertificateRole) throws -> Data {
            let identity = try lifecycle.identity(role: role, now: issuedAt)
            var privateKey: SecKey?
            XCTAssertEqual(SecIdentityCopyPrivateKey(identity.identity, &privateKey), errSecSuccess)
            let key = try XCTUnwrap(privateKey)
            XCTAssertNil(SecKeyCopyExternalRepresentation(key, nil))
            return try ClusterWorkerCertificateRequests.makeRequest(
                privateKey: Certificate.PrivateKey(key), clusterID: cluster, nodeID: node, role: role
            )
        }
        return try ClusterWorkerCertificateRequests(
            nodeAgentServerDER: request(.nodeAgentServer), nodeAgentClientDER: request(.nodeAgentClient)
        )
    }

    func assertCommitted(_ receipt: ClusterWorkerEnrollmentReceipt, token: ClusterEnrollmentToken) throws {
        let node = token.invitation.workerNodeUUID.uuidString.lowercased()
        try store.withValidatedConnection(readOnly: true) { connection in
            let count = try connection.query("SELECT COUNT(*) FROM cluster_nodes WHERE role = 'worker'")
            XCTAssertEqual(count, [["1"]])
            XCTAssertEqual(try connection.query("""
                SELECT node_uuid, server_certificate_sha256, client_certificate_sha256 FROM cluster_nodes WHERE role = 'worker'
                """), [[node, ClusterEnrollmentToken.digest(receipt.certificates.nodeAgentServerDER),
                         ClusterEnrollmentToken.digest(receipt.certificates.nodeAgentClientDER)]])
            XCTAssertEqual(try connection.query("SELECT membership_epoch FROM cluster_identity"), [["2"]])
            XCTAssertEqual(try connection.query("""
                SELECT token_id, membership_epoch, client_der_base64 FROM cluster_enrollment_public_receipts
                """), [[token.invitation.tokenID.uuidString.lowercased(), "2",
                         receipt.certificates.nodeAgentClientDER.base64EncodedString()]])
        }
    }
}

private func withNoninteractiveEnrollmentFixture(_ test: (EnrollmentFixture) throws -> Void) throws {
    // File Keychains can ignore per-query interaction options.
    var previousInteraction = DarwinBoolean(false)
    try requireEnrollmentKeychainSuccess(SecKeychainGetUserInteractionAllowed(&previousInteraction))
    try requireEnrollmentKeychainSuccess(SecKeychainSetUserInteractionAllowed(false))
    defer {
        XCTAssertEqual(SecKeychainSetUserInteractionAllowed(previousInteraction.boolValue), errSecSuccess)
    }
    try withEnrollmentFixture(test)
}

private func withEnrollmentFixture(_ test: (EnrollmentFixture) throws -> Void) throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "hostwright-enrollment-\(UUID().uuidString)", isDirectory: true
    )
    try FileManager.default.createDirectory(
        at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
    )
    defer { try? FileManager.default.removeItem(at: root) }
    let control = try makeKeychain(root.appendingPathComponent("control.keychain-db"))
    defer { XCTAssertEqual(SecKeychainDelete(control), errSecSuccess) }
    let worker = try makeKeychain(root.appendingPathComponent("worker.keychain-db"))
    defer { XCTAssertEqual(SecKeychainDelete(worker), errSecSuccess) }
    let store = SQLiteStateStore(path: root.appendingPathComponent("state.sqlite").path)
    try store.migrate()
    _ = try ClusterControlBootstrap(store: store, keychain: control).initialize()
    let issuedAt = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
    try test(EnrollmentFixture(
        root: root, store: store, issuedAt: issuedAt, controlKeychain: control, workerKeychain: worker
    ))
}

private func makeKeychain(_ url: URL) throws -> SecKeychain {
    let password = Data(UUID().uuidString.utf8)
    var result: SecKeychain?
    let created = url.path.withCString { path in
        password.withUnsafeBytes { bytes in
            SecKeychainCreate(path, UInt32(bytes.count), bytes.baseAddress, false, nil, &result)
        }
    }
    try requireEnrollmentKeychainSuccess(created)
    let keychain = try XCTUnwrap(result)
    let unlocked = password.withUnsafeBytes { bytes in
        SecKeychainUnlock(keychain, UInt32(bytes.count), bytes.baseAddress, true)
    }
    if unlocked != errSecSuccess {
        XCTAssertEqual(SecKeychainDelete(keychain), errSecSuccess)
        try requireEnrollmentKeychainSuccess(unlocked)
    }
    return keychain
}

private func requireEnrollmentKeychainSuccess(_ status: OSStatus) throws {
    guard status == errSecSuccess else { throw ClusterCertificateLifecycleError.keychainFailure(status) }
}
