import Foundation
import Security
import XCTest
@testable import HostwrightCluster
@testable import HostwrightState

final class ClusterControlLeafRenewalTests: XCTestCase {
    func testClientRenewalRecoversTheSameKeyAndCertificateAfterBootstrapExpiry() throws {
        try withFixture { fixture in
            let bootstrap = try fixture.enrollment(at: fixture.issuedAt).controlClientIdentity()
            XCTAssertTrue(try fixture.journal().isEmpty)
            let afterBootstrap = fixture.issuedAt.addingTimeInterval(7 * 86_400 + 5)
            try fixture.stageFailure("record_certificates", before: "UPDATE OF certificates_json ON cluster_control_leaf_credentials")
            XCTAssertThrowsError(try fixture.enrollment(at: afterBootstrap).controlClientIdentity())
            let reserved = try XCTUnwrap(fixture.journal().first)
            let owner = try XCTUnwrap(reserved[1].flatMap(UUID.init(uuidString:)))
            XCTAssertEqual(reserved[0], "pending")
            XCTAssertNil(reserved[2])
            let keychain = ClusterCertificateKeychainStore(keychain: fixture.keychain)
            let authority = try fixture.authority()
            let clusterID = ClusterID(uuid: authority.clusterUUID)
            let nodeID = ClusterNodeID(uuid: authority.controlNodeUUID)
            let generation = try ClusterCertificateGeneration(UInt64(authority.authorityGeneration))
            let prepared = try keychain.prepareWorkerCertificateRequests(
                clusterID: clusterID, nodeID: nodeID, generation: generation, owner: owner, createIfMissing: false
            )
            try fixture.clearFailure("record_certificates")

            try fixture.stageFailure("activate_leaf", before: "UPDATE OF state ON cluster_control_leaf_credentials")
            XCTAssertThrowsError(try fixture.enrollment(at: afterBootstrap).controlClientIdentity())
            let pending = try XCTUnwrap(fixture.journal().first)
            XCTAssertEqual(pending[0], "pending")
            XCTAssertEqual(pending[1], owner.uuidString.lowercased())
            let certificates = try JSONDecoder().decode(
                ClusterWorkerEnrollmentCertificates.self, from: Data(XCTUnwrap(pending[2]).utf8)
            )
            let fingerprint = ClusterEnrollmentToken.digest(certificates.nodeAgentClientDER)
            let installed = try keychain.workerIdentity(
                clusterID: clusterID, nodeID: nodeID, generation: generation, owner: owner, role: .nodeAgentClient,
                fingerprint: fingerprint, authorityDER: certificates.authorityDER
            )
            try fixture.clearFailure("activate_leaf")

            let restarted = fixture.enrollment(at: afterBootstrap)
            let renewed = try restarted.controlClientIdentity()
            XCTAssertEqual(renewed.credential.certificateSHA256, fingerprint)
            XCTAssertNotEqual(renewed.credential.certificateSHA256, bootstrap.credential.certificateSHA256)
            XCTAssertEqual(renewed.credential.references.keyPersistentReference, installed.credential.references.keyPersistentReference)
            let requests = try keychain.prepareWorkerCertificateRequests(
                clusterID: clusterID, nodeID: nodeID, generation: generation, owner: owner, createIfMissing: false
            )
            XCTAssertEqual(try prepared.validatedPublicKeys(clusterUUID: authority.clusterUUID, nodeUUID: authority.controlNodeUUID).client,
                           try requests.validatedPublicKeys(clusterUUID: authority.clusterUUID, nodeUUID: authority.controlNodeUUID).client)
            let material = try restarted.controlTransportMaterial(for: authority)
            XCTAssertEqual(material.identity.credential.certificateSHA256, fingerprint)
            XCTAssertTrue(material.trust.authorities.contains { $0.certificateSHA256 == authority.authoritySHA256 })
            XCTAssertEqual(try fixture.journal().first?[0], "active")
            XCTAssertEqual(try fixture.journal().first?[1], owner.uuidString.lowercased())
        }
    }

    func testRenewalRefusesSameGenerationConflictAndPreservesAnOlderScopeOwner() throws {
        try withFixture { fixture in
            let due = fixture.issuedAt.addingTimeInterval(6 * 86_400)
            let old = try fixture.enrollment(at: due).controlClientIdentity()
            let authority = try fixture.authority()
            let row = try XCTUnwrap(fixture.journal().first)
            let owner = try XCTUnwrap(row[1].flatMap(UUID.init(uuidString:)))
            try fixture.store.withValidatedConnection { connection in
                try connection.run("UPDATE cluster_identity SET recovery_hold = 1")
            }
            XCTAssertThrowsError(try fixture.enrollment(at: due).controlTransportMaterial(for: authority))
            try fixture.store.withValidatedConnection { connection in
                try connection.run("UPDATE cluster_identity SET recovery_hold = 0")
                try connection.run("UPDATE cluster_control_leaf_credentials SET authority_sha256 = ?", bindings: [.text(String(repeating: "a", count: 64))])
            }
            XCTAssertThrowsError(try fixture.enrollment(at: due).controlClientIdentity()) {
                XCTAssertEqual($0 as? ClusterCertificateRotationError, .conflictingRequest)
            }
            try fixture.store.withValidatedConnection { connection in
                try connection.run("UPDATE cluster_control_leaf_credentials SET authority_sha256 = ?", bindings: [.text(authority.authoritySHA256)])
            }
            let originalMetadata = try fixture.lifecycle.metadata(now: due)
            let oldCA = try XCTUnwrap(originalMetadata.generations.first).authority.authority.certificateDER
            let advanced = try fixture.lifecycle.beginRotation(leafValidity: 7 * 86_400, now: due)
            let ca = try XCTUnwrap(advanced.generations.first(where: { $0.generation == advanced.currentGeneration })).authority.authority
            let next = Int64(advanced.currentGeneration.value)
            try fixture.store.withValidatedConnection { connection in
                try connection.transaction {
                    try connection.run("""
                        UPDATE cluster_identity SET certificate_generation = ?, ca_certificate_sha256 = ?, ca_certificate_der_base64 = ?
                        """, bindings: [.int64(next), .text(ca.certificateSHA256), .text(ca.certificateDER.base64EncodedString())])
                    try connection.run("UPDATE cluster_nodes SET certificate_generation = ? WHERE role = 'control'", bindings: [.int64(next)])
                }
            }
            let newAuthority = try fixture.authority()
            let renewed = try fixture.enrollment(at: due).controlTransportMaterial(for: newAuthority)
            XCTAssertEqual(renewed.identity.credential.identity.generation.value, UInt64(next))
            XCTAssertNotEqual(renewed.identity.credential.certificateSHA256, old.credential.certificateSHA256)
            XCTAssertTrue(try fixture.journal().isEmpty)
            XCTAssertNoThrow(try ClusterCertificateKeychainStore(keychain: fixture.keychain).workerIdentity(
                clusterID: ClusterID(uuid: authority.clusterUUID), nodeID: ClusterNodeID(uuid: authority.controlNodeUUID),
                generation: ClusterCertificateGeneration(UInt64(authority.authorityGeneration)), owner: owner, role: .nodeAgentClient,
                fingerprint: old.credential.certificateSHA256, authorityDER: oldCA
            ))
        }
    }

    private func withFixture(_ run: (ControlLeafFixture) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hostwright-control-renewal-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let password = Data(UUID().uuidString.utf8)
        var created: SecKeychain?
        let status = directory.appendingPathComponent("control.keychain-db").path.withCString { path in
            password.withUnsafeBytes { SecKeychainCreate(path, UInt32($0.count), $0.baseAddress, false, nil, &created) }
        }
        XCTAssertEqual(status, errSecSuccess)
        let keychain = try XCTUnwrap(created)
        defer { SecKeychainDelete(keychain) }
        let unlock = password.withUnsafeBytes { SecKeychainUnlock(keychain, UInt32($0.count), $0.baseAddress, true) }
        XCTAssertEqual(unlock, errSecSuccess)
        let issuedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let store = SQLiteStateStore(path: directory.appendingPathComponent("control.sqlite").path)
        try store.migrate()
        let lifecycle = try ClusterCertificateLifecycle(
            metadataDirectory: ClusterCertificateLifecycle.controlMetadataDirectory(for: store.configuration), keychain: keychain
        )
        _ = try ClusterControlIdentityRepository(store: store).initialize(
            productVersion: "0.0.3", hasPersistedCredentials: { false }, recover: { _, _ in nil }
        ) { cluster, node in
            let metadata = try lifecycle.bootstrap(
                clusterID: ClusterID(uuid: cluster), nodeID: ClusterNodeID(uuid: node), roles: [.nodeAgentClient],
                leafValidity: 7 * 86_400, now: issuedAt
            )
            let authority = try XCTUnwrap(metadata.generations.first).authority.authority
            return try ClusterControlCertificate(
                clusterUUID: cluster, nodeUUID: node, generation: Int64(authority.generation.value), authorityDER: authority.certificateDER
            )
        }
        try run(ControlLeafFixture(store: store, lifecycle: lifecycle, keychain: keychain, issuedAt: issuedAt))
    }
}

private struct ControlLeafFixture {
    let store: SQLiteStateStore
    let lifecycle: ClusterCertificateLifecycle
    let keychain: SecKeychain
    let issuedAt: Date

    func enrollment(at now: Date) -> ClusterEnrollmentAuthority {
        ClusterEnrollmentAuthority(store: SQLiteStateStore(configuration: store.configuration), keychain: keychain, clock: { now })
    }

    func authority() throws -> ClusterWorkerRemovalAuthority {
        try XCTUnwrap(ClusterWorkerRemovalRepository(store: store).controlAuthority())
    }

    func journal() throws -> [[String?]] {
        try store.withValidatedConnection(readOnly: true) {
            try $0.query("SELECT state, owner_uuid, certificates_json FROM cluster_control_leaf_credentials ORDER BY state")
        }
    }

    func stageFailure(_ name: String, before event: String) throws {
        try store.withValidatedConnection {
            try $0.run("CREATE TRIGGER \(name) BEFORE \(event) BEGIN SELECT RAISE(ABORT, 'interrupted'); END")
        }
    }

    func clearFailure(_ name: String) throws {
        try store.withValidatedConnection { try $0.run("DROP TRIGGER \(name)") }
    }
}
