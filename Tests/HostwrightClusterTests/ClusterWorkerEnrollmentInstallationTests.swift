import Foundation
import Security
import XCTest

@testable import HostwrightCluster
@testable import HostwrightState

final class ClusterWorkerEnrollmentInstallationTests: XCTestCase {
    func testNativeWorkerInstallationRecoversAfterMembershipCommitFailure() throws {
        try withWorkerInstallationFixture { fixture in
            let original = fixture.worker()
            let enrollment = try fixture.enroll(original)
            try fixture.workerStore.withValidatedConnection { connection in
                try connection.run("""
                    CREATE TRIGGER abort_worker_membership BEFORE INSERT ON cluster_membership
                    BEGIN SELECT RAISE(ABORT, 'worker membership interrupted'); END
                    """)
            }
            XCTAssertThrowsError(try original.install(
                enrollment.receipt, for: enrollment.token, matching: enrollment.requests,
                authenticatedControl: enrollment.control, now: fixture.issuedAt
            )) { XCTAssertTrue(String(describing: $0).contains("worker membership interrupted")) }
            XCTAssertThrowsError(try original.activeIdentity(role: .nodeAgentServer, now: fixture.issuedAt)) {
                XCTAssertEqual($0 as? ClusterWorkerCredentialError, .unavailable)
            }
            try fixture.workerStore.withValidatedConnection { connection in
                XCTAssertEqual(try connection.query("SELECT owner_uuid FROM cluster_worker_credential_owners"), [[
                    enrollment.token.invitation.tokenID.uuidString.lowercased()
                ]])
                XCTAssertTrue(try connection.query("SELECT 1 FROM cluster_membership").isEmpty)
                try connection.run("DROP TRIGGER abort_worker_membership")
            }

            let reopened = ClusterWorkerEnrollmentInstallation(
                store: SQLiteStateStore(configuration: fixture.workerStore.configuration), keychain: fixture.workerKeychain
            )
            let recoveredRequests = try reopened.prepare(for: enrollment.token, now: fixture.issuedAt)
            XCTAssertEqual(try recoveredRequests.validatedPublicKeys(for: enrollment.token.invitation).server,
                           try enrollment.requests.validatedPublicKeys(for: enrollment.token.invitation).server)
            try reopened.install(
                enrollment.receipt, for: enrollment.token, matching: recoveredRequests,
                authenticatedControl: enrollment.control, now: fixture.issuedAt
            )
            let recoveredIdentity = try reopened.activeIdentity(role: .nodeAgentServer, now: fixture.issuedAt)
            try reopened.install(
                enrollment.receipt, for: enrollment.token, matching: recoveredRequests,
                authenticatedControl: enrollment.control, now: fixture.issuedAt
            )
            XCTAssertEqual(try reopened.activeIdentity(role: .nodeAgentServer, now: fixture.issuedAt).credential,
                           recoveredIdentity.credential)
            try fixture.assertInstalled(enrollment, worker: reopened)

            let wrongKeychain = ClusterWorkerEnrollmentInstallation(store: fixture.workerStore, keychain: fixture.controlKeychain)
            XCTAssertThrowsError(try wrongKeychain.activeIdentity(role: .nodeAgentServer, now: fixture.issuedAt))
            XCTAssertThrowsError(try wrongKeychain.prepare(for: enrollment.token, now: fixture.issuedAt)) {
                XCTAssertEqual($0 as? ClusterCertificateLifecycleError, .tampered)
            }
            XCTAssertEqual(try reopened.activeIdentity(role: .nodeAgentServer, now: fixture.issuedAt).credential,
                           recoveredIdentity.credential)
        }
    }

    func testWorkerInstallRejectsWrongControlAndConflictingReplayWithoutChangingMembership() throws {
        try withWorkerInstallationFixture { fixture in
            let worker = fixture.worker()
            let enrollment = try fixture.enroll(worker)
            let certificates = enrollment.receipt.certificates
            let wrongControl = try enrollment.token.pinnedVerifier(authorityDER: certificates.authorityDER).verify(
                peerCertificateDER: certificates.nodeAgentClientDER,
                expectedIdentity: enrollment.token.certificateIdentity(node: enrollment.token.invitation.workerNodeUUID, role: .nodeAgentClient),
                nowMilliseconds: UInt64(ClusterEnrollmentToken.milliseconds(fixture.issuedAt))
            )
            XCTAssertThrowsError(try worker.install(
                enrollment.receipt, for: enrollment.token, matching: enrollment.requests,
                authenticatedControl: wrongControl, now: fixture.issuedAt
            )) { XCTAssertEqual($0 as? ClusterWorkerCredentialError, .invalidAuthority) }
            XCTAssertThrowsError(try worker.activeIdentity(role: .nodeAgentServer, now: fixture.issuedAt))

            let controlStore = ClusterWorkerEnrollmentInstallation(store: fixture.controlStore, keychain: fixture.controlKeychain)
            XCTAssertThrowsError(try controlStore.prepare(for: enrollment.token, now: fixture.issuedAt)) {
                XCTAssertEqual($0 as? ClusterWorkerCredentialError, .invalidAuthority)
            }
            try worker.install(
                enrollment.receipt, for: enrollment.token, matching: enrollment.requests,
                authenticatedControl: enrollment.control, now: fixture.issuedAt
            )
            let changedEpoch = try ClusterWorkerEnrollmentReceipt(
                certificates: certificates, membershipEpoch: enrollment.receipt.membershipEpoch + 1
            )
            XCTAssertThrowsError(try worker.install(
                changedEpoch, for: enrollment.token, matching: enrollment.requests,
                authenticatedControl: enrollment.control, now: fixture.issuedAt
            )) { XCTAssertEqual($0 as? ClusterWorkerCredentialError, .conflictingReplay) }
            try fixture.assertInstalled(enrollment, worker: worker)
        }
    }
}

private struct WorkerInstallationFixture {
    struct Enrollment {
        let token: ClusterEnrollmentToken
        let requests: ClusterWorkerCertificateRequests
        let receipt: ClusterWorkerEnrollmentReceipt
        let control: ClusterCertificatePeer
    }

    let controlStore: SQLiteStateStore
    let workerStore: SQLiteStateStore
    let controlKeychain: SecKeychain
    let workerKeychain: SecKeychain
    let issuedAt: Date

    func worker() -> ClusterWorkerEnrollmentInstallation {
        ClusterWorkerEnrollmentInstallation(store: workerStore, keychain: workerKeychain)
    }

    func enroll(_ worker: ClusterWorkerEnrollmentInstallation) throws -> Enrollment {
        let moment = issuedAt
        let authority = ClusterEnrollmentAuthority(store: controlStore, keychain: controlKeychain, clock: { moment })
        let token = try authority.issue(nodeName: "worker-install", address: "worker.local:8443")
        let requests = try worker.prepare(for: token, now: moment)
        let challenge = try authority.makeChallenge()
        let binding = try ClusterEnrollmentToken.newSecret()
        let proof = try token.proof(
            by: .worker, context: requests.proofContext(channelBinding: binding, challenge: challenge), now: moment
        )
        let receipt = try authority.enrollWorkerWithReceipt(
            tokenID: token.invitation.tokenID, proof: proof, requests: requests, channelBinding: binding, challenge: challenge
        )
        let lifecycle = try ClusterCertificateLifecycle(
            metadataDirectory: ClusterCertificateLifecycle.controlMetadataDirectory(for: controlStore.configuration),
            keychain: controlKeychain
        )
        let control = try lifecycle.identity(role: .nodeAgentClient, now: moment)
        let peer = try token.pinnedVerifier(authorityDER: receipt.certificates.authorityDER).verify(
            peerCertificateDER: control.credential.certificateDER,
            expectedIdentity: token.certificateIdentity(node: token.invitation.controlNodeUUID, role: .nodeAgentClient),
            nowMilliseconds: UInt64(ClusterEnrollmentToken.milliseconds(moment))
        )
        return Enrollment(token: token, requests: requests, receipt: receipt, control: peer)
    }

    func assertInstalled(_ enrollment: Enrollment, worker: ClusterWorkerEnrollmentInstallation) throws {
        let receipt = enrollment.receipt
        let identity = try ClusterWorkerMembershipRepository(store: workerStore).workerCredential()
        XCTAssertEqual(identity.clusterUUID, enrollment.token.invitation.clusterUUID)
        XCTAssertEqual(identity.nodeUUID, enrollment.token.invitation.workerNodeUUID)
        XCTAssertEqual(identity.controlNodeUUID, enrollment.token.invitation.controlNodeUUID)
        XCTAssertEqual(identity.membershipEpoch, receipt.membershipEpoch)
        XCTAssertEqual(identity.owner, enrollment.token.invitation.tokenID)
        XCTAssertEqual(identity.authorityDER, receipt.certificates.authorityDER)
        for (role, der) in [(ClusterCertificateRole.nodeAgentServer, receipt.certificates.nodeAgentServerDER),
                            (.nodeAgentClient, receipt.certificates.nodeAgentClientDER)] {
            let keyHandle = try worker.activeIdentity(role: role, now: issuedAt)
            XCTAssertEqual(keyHandle.credential.certificateDER, der)
            var privateKey: SecKey?
            XCTAssertEqual(SecIdentityCopyPrivateKey(keyHandle.identity, &privateKey), errSecSuccess)
            let key = try XCTUnwrap(privateKey)
            XCTAssertNil(SecKeyCopyExternalRepresentation(key, nil))
            let challenge = try ClusterEnrollmentToken.newSecret()
            let signature = try XCTUnwrap(SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, challenge as CFData, nil))
            let certificate = try XCTUnwrap(SecCertificateCreateWithData(nil, der as CFData))
            let publicKey = try XCTUnwrap(SecCertificateCopyKey(certificate))
            XCTAssertTrue(SecKeyVerifySignature(publicKey, .ecdsaSignatureMessageX962SHA256, challenge as CFData, signature, nil))
        }
    }
}

private func withWorkerInstallationFixture(_ test: (WorkerInstallationFixture) throws -> Void) throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "hostwright-worker-install-\(UUID().uuidString)", isDirectory: true
    )
    try FileManager.default.createDirectory(
        at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
    )
    defer { try? FileManager.default.removeItem(at: root) }
    let control = try makeKeychain(root.appendingPathComponent("control.keychain-db"))
    defer { SecKeychainDelete(control) }
    let worker = try makeKeychain(root.appendingPathComponent("worker.keychain-db"))
    defer { SecKeychainDelete(worker) }
    let controlStore = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
    let workerStore = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
    try controlStore.migrate()
    try workerStore.migrate()
    _ = try ClusterControlBootstrap(store: controlStore, keychain: control).initialize()
    let issuedAt = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
    try test(WorkerInstallationFixture(
        controlStore: controlStore, workerStore: workerStore, controlKeychain: control, workerKeychain: worker, issuedAt: issuedAt
    ))
}

private func makeKeychain(_ url: URL) throws -> SecKeychain {
    let password = Data(UUID().uuidString.utf8)
    var created: SecKeychain?
    let status = url.path.withCString { path in
        password.withUnsafeBytes { bytes in
            SecKeychainCreate(path, UInt32(bytes.count), bytes.baseAddress, false, nil, &created)
        }
    }
    XCTAssertEqual(status, errSecSuccess)
    let keychain = try XCTUnwrap(created)
    let unlocked = password.withUnsafeBytes { bytes in
        SecKeychainUnlock(keychain, UInt32(bytes.count), bytes.baseAddress, true)
    }
    XCTAssertEqual(unlocked, errSecSuccess)
    return keychain
}
