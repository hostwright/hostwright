import Foundation
import Security
import XCTest

@testable import HostwrightCluster
@testable import HostwrightState

final class ClusterControlBootstrapTests: XCTestCase {
    func testBootstrapPersistsOneControlAndReopensTheOriginalNonExportableCA() throws {
        try withFixture { fixture in
            let created = try fixture.bootstrap()
            let lifecycle = try fixture.lifecycle()
            let metadata = try lifecycle.metadata()
            let active = try XCTUnwrap(metadata.generations.first)
            XCTAssertEqual(metadata.clusterID, ClusterID(uuid: created.clusterUUID))
            XCTAssertEqual(metadata.nodeID, ClusterNodeID(uuid: created.controlNodeUUID))
            XCTAssertEqual(created.authorityFingerprintSHA256, active.authority.authority.certificateSHA256)
            XCTAssertEqual(created.certificateGeneration, 1)
            XCTAssertTrue(created.created)

            var authorityKey: CFTypeRef?
            XCTAssertEqual(SecItemCopyMatching([
                kSecClass: kSecClassKey,
                kSecMatchItemList: [active.authority.references.keyPersistentReference],
                kSecMatchSearchList: [fixture.keychain],
                kSecReturnRef: true,
                kSecMatchLimit: kSecMatchLimitOne
            ] as CFDictionary, &authorityKey), errSecSuccess)
            let storedKey = try XCTUnwrap(authorityKey)
            XCTAssertEqual(CFGetTypeID(storedKey), SecKeyGetTypeID())
            let key = storedKey as! SecKey
            XCTAssertNil(SecKeyCopyExternalRepresentation(key, nil))
            let witness = Data("hostwright bootstrap verification".utf8)
            let signature = try XCTUnwrap(SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, witness as CFData, nil))
            let ca = try XCTUnwrap(SecCertificateCreateWithData(nil, active.authority.authority.certificateDER as CFData))
            let publicKey = try XCTUnwrap(SecCertificateCopyKey(ca))
            XCTAssertTrue(SecKeyVerifySignature(publicKey, .ecdsaSignatureMessageX962SHA256, witness as CFData, signature, nil))

            let leaf = try lifecycle.identity(role: .nodeAgentClient)
            XCTAssertEqual(leaf.credential.identity.nodeID, metadata.nodeID)
            XCTAssertEqual(leaf.credential.identity.clusterID, metadata.clusterID)
            XCTAssertEqual(leaf.certificateChain.count, 1)

            let reopened = try fixture.bootstrap()
            XCTAssertFalse(reopened.created)
            XCTAssertEqual(reopened.clusterUUID, created.clusterUUID)
            XCTAssertEqual(reopened.controlNodeUUID, created.controlNodeUUID)
            XCTAssertEqual(reopened.authorityFingerprintSHA256, created.authorityFingerprintSHA256)
            XCTAssertEqual(try fixture.lifecycle().metadata(), metadata)
            try fixture.store.withValidatedConnection(readOnly: true) { connection in
                XCTAssertEqual(try connection.query(
                    "SELECT node_uuid, name, role, certificate_generation FROM cluster_nodes"
                ), [[created.controlNodeUUID.uuidString.lowercased(), "control", "control", "1"]])
                XCTAssertEqual(try connection.query("""
                    SELECT ca_certificate_der_base64, ca_certificate_sha256, membership_epoch
                    FROM cluster_identity
                    """), [[
                    active.authority.authority.certificateDER.base64EncodedString(),
                    created.authorityFingerprintSHA256, "1"
                ]])
            }
        }
    }

    func testDatabaseFailureAfterKeychainProvisioningRecoversTheExactReservation() throws {
        try withFixture { fixture in
            try fixture.store.withValidatedConnection { connection in
                try connection.run("""
                    CREATE TRIGGER abort_control_publication BEFORE INSERT ON cluster_nodes
                    BEGIN SELECT RAISE(ABORT, 'control publication interrupted'); END
                    """)
            }
            XCTAssertThrowsError(try fixture.bootstrap()) {
                XCTAssertTrue(String(describing: $0).contains("control publication interrupted"))
            }

            let persisted = try fixture.lifecycle().metadata()
            let active = try XCTUnwrap(persisted.generations.first)
            try fixture.store.withValidatedConnection { connection in
                XCTAssertEqual(try connection.query("""
                    SELECT cluster_uuid, control_node_uuid, ca_certificate_sha256 FROM cluster_identity
                    """), [[persisted.clusterID.rawValue, persisted.nodeID.rawValue, nil]])
                XCTAssertTrue(try connection.query("SELECT 1 FROM cluster_nodes").isEmpty)
                try connection.run("DROP TRIGGER abort_control_publication")
            }

            let completed = try fixture.bootstrap()
            XCTAssertTrue(completed.created)
            XCTAssertEqual(completed.clusterUUID.uuidString.lowercased(), persisted.clusterID.rawValue)
            XCTAssertEqual(completed.controlNodeUUID.uuidString.lowercased(), persisted.nodeID.rawValue)
            XCTAssertEqual(completed.authorityFingerprintSHA256, active.authority.authority.certificateSHA256)
            XCTAssertEqual(try fixture.lifecycle().metadata(), persisted)
            XCTAssertFalse(try fixture.bootstrap().created)
        }
    }

    func testEnrolledWorkerRefusesBeforeOpeningControlCredentials() throws {
        try withFixture { fixture in
            try fixture.store.withValidatedConnection { connection in
                let identifiers = (0..<3).map { _ in SQLiteValue.text(UUID().uuidString.lowercased()) }
                try connection.run("""
                    INSERT INTO cluster_membership (
                        singleton, cluster_uuid, node_uuid, control_node_uuid, ca_certificate_sha256,
                        certificate_generation, membership_epoch
                    ) VALUES (1, ?, ?, ?, ?, 1, 1)
                    """, bindings: identifiers + [.text(String(repeating: "a", count: 64))])
            }
            XCTAssertThrowsError(try fixture.bootstrap()) {
                XCTAssertEqual($0 as? ClusterIdentityBootstrapError, .workerMembership)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: try fixture.metadataDirectory.path))
            try fixture.store.withValidatedConnection(readOnly: true) { connection in
                XCTAssertTrue(try connection.query("SELECT 1 FROM cluster_identity").isEmpty)
                XCTAssertTrue(try connection.query("SELECT 1 FROM cluster_nodes").isEmpty)
            }
        }
    }

    func testCannotReplaceFinalizedCredentialsUsingAnotherKeychain() throws {
        try withFixture { fixture in
            let original = try fixture.bootstrap()
            let metadata = try fixture.lifecycle().metadata()
            let unrelatedKeychain = try openKeychain(at: fixture.root.appendingPathComponent("unrelated.keychain-db"))
            defer { SecKeychainDelete(unrelatedKeychain) }
            XCTAssertThrowsError(try ClusterControlBootstrap(store: fixture.store, keychain: unrelatedKeychain).initialize())
            XCTAssertEqual(try fixture.lifecycle().metadata(), metadata)

            let reopened = try fixture.bootstrap()
            XCTAssertFalse(reopened.created)
            XCTAssertEqual(reopened.clusterUUID, original.clusterUUID)
            XCTAssertEqual(reopened.authorityFingerprintSHA256, original.authorityFingerprintSHA256)
        }
    }

    func testOrphanedCredentialsRequireTheirOriginalStateReservation() throws {
        try withFixture { fixture in
            let lifecycle = try fixture.lifecycle()
            let original = try lifecycle.bootstrap(
                clusterID: ClusterID(uuid: UUID()),
                nodeID: ClusterNodeID(uuid: UUID()),
                roles: [.nodeAgentClient]
            )
            XCTAssertThrowsError(try fixture.bootstrap()) {
                XCTAssertEqual($0 as? ClusterIdentityBootstrapError, .unboundCredentials)
            }
            XCTAssertEqual(try lifecycle.metadata(), original)
            try fixture.store.withValidatedConnection(readOnly: true) { connection in
                XCTAssertTrue(try connection.query("SELECT 1 FROM cluster_identity").isEmpty)
            }
        }
    }
}

private struct Fixture {
    let root: URL
    let store: SQLiteStateStore
    let keychain: SecKeychain

    var metadataDirectory: URL {
        get throws { try ClusterCertificateLifecycle.controlMetadataDirectory(for: store.configuration) }
    }

    func lifecycle() throws -> ClusterCertificateLifecycle {
        try ClusterCertificateLifecycle(metadataDirectory: metadataDirectory, keychain: keychain)
    }

    func bootstrap() throws -> ClusterControlIdentity {
        try ClusterControlBootstrap(store: store, keychain: keychain).initialize()
    }
}

private func withFixture(_ test: (Fixture) throws -> Void) throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "hostwright-control-bootstrap-\(UUID().uuidString)", isDirectory: true
    )
    try FileManager.default.createDirectory(
        at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
    )
    defer { try? FileManager.default.removeItem(at: root) }

    let keychain = try openKeychain(at: root.appendingPathComponent("control.keychain-db"))
    defer { SecKeychainDelete(keychain) }
    let store = SQLiteStateStore(path: root.appendingPathComponent("state.sqlite").path)
    try store.migrate()
    try test(Fixture(root: root, store: store, keychain: keychain))
}

private func openKeychain(at url: URL) throws -> SecKeychain {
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
