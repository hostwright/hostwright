import Foundation
import HostwrightCore
import HostwrightRuntime
import XCTest

@testable import HostwrightState

final class ClusterSecretPolicyRepositoryTests: XCTestCase {
    func testDefaultDenialAndProjectOverrideOfWorkerPolicy() throws {
        try withPolicy { fixture in
            let policy = fixture.policy
            let global = try policy.resolve(node: "build-worker", project: nil)
            let project = try policy.resolve(node: fixture.worker.uuidString, project: "build")
            XCTAssertEqual(global, .init(nodeUUID: fixture.worker, projectUUID: nil))
            XCTAssertEqual(project, .init(nodeUUID: fixture.worker, projectUUID: fixture.project))
            XCTAssertEqual(try policy.resolve(node: "build-worker", project: fixture.project.uuidString), project)
            XCTAssertThrowsError(try policy.resolve(node: "build-worker", project: "absent")) {
                XCTAssertEqual($0 as? ClusterSecretPolicyError, .targetUnavailable)
            }
            XCTAssertThrowsError(try policy.resolve(node: "control", project: nil))
            XCTAssertFalse(try fixture.allows(fixture.project))

            try policy.set(allowed: true, scope: project)
            XCTAssertTrue(try fixture.allows(fixture.project))
            XCTAssertFalse(try fixture.allows(fixture.otherProject))
            try policy.set(allowed: true, scope: global)
            try policy.set(allowed: false, scope: project)
            XCTAssertFalse(try fixture.allows(fixture.project))
            XCTAssertTrue(try fixture.allows(fixture.otherProject))
            XCTAssertFalse(try fixture.allows(UUID()))

            try policy.set(allowed: true, scope: project)
            XCTAssertTrue(try fixture.allows(fixture.project))
            try policy.set(allowed: false, scope: global)
            XCTAssertFalse(try fixture.allows(fixture.project))
            XCTAssertFalse(try fixture.allows(fixture.otherProject))
            try policy.set(allowed: true, scope: project)
            XCTAssertTrue(try fixture.allows(fixture.project))
            try fixture.exec("UPDATE cluster_secret_policy SET authorized_epoch = authorized_epoch + 1 WHERE project_uuid IS NOT NULL")
            XCTAssertFalse(try fixture.allows(fixture.project))
        }
    }

    func testGrantFailsClosedForExpiredRevokedOrHeldWorker() throws {
        try withPolicy { fixture in
            let scope = try fixture.policy.resolve(node: "build-worker", project: "build")
            try fixture.policy.set(allowed: true, scope: scope)
            XCTAssertTrue(try fixture.allows(fixture.project))
            XCTAssertFalse(try fixture.policy.allowsWorker(
                fixture.worker, projectUUID: fixture.project, now: fixture.now.addingTimeInterval(60)
            ))

            try fixture.exec("UPDATE cluster_identity SET recovery_hold = 1")
            XCTAssertFalse(try fixture.allows(fixture.project))
            XCTAssertThrowsError(try fixture.policy.set(allowed: true, scope: scope))
            try fixture.exec("UPDATE cluster_identity SET recovery_hold = 0")
            try fixture.exec("UPDATE cluster_nodes SET requires_reauthorization = 1 WHERE name = 'build-worker'")
            XCTAssertFalse(try fixture.allows(fixture.project))
            XCTAssertThrowsError(try fixture.policy.resolve(node: "build-worker", project: nil))
            try fixture.exec("UPDATE cluster_nodes SET requires_reauthorization = 0, certificate_generation = 2 WHERE name = 'build-worker'")
            XCTAssertFalse(try fixture.allows(fixture.project))
            try fixture.exec("UPDATE cluster_nodes SET certificate_generation = 1 WHERE name = 'build-worker'")
            let removal = ClusterWorkerRemovalRepository(store: fixture.store)
            let authority = try XCTUnwrap(removal.controlAuthority())
            _ = try removal.revokeWorker(fixture.worker, authority: authority, operationUUID: UUID(), now: fixture.now)
            XCTAssertFalse(try fixture.allows(fixture.project))
            XCTAssertThrowsError(try fixture.policy.set(allowed: true, scope: scope))
            let remaining = try fixture.store.withValidatedConnection(readOnly: true) {
                try $0.query("SELECT 1 FROM cluster_secret_policy")
            }
            XCTAssertTrue(remaining.isEmpty)
        }
    }

    func testOlderBackupCannotRestoreAWithdrawnGrant() throws {
        try withPolicy { fixture in
            let scope = try fixture.policy.resolve(node: "build-worker", project: "build")
            try fixture.policy.set(allowed: true, scope: scope)
            XCTAssertTrue(try fixture.allows(fixture.project))
            let maintenance = try StateMaintenanceService(store: fixture.store)
            let backup = try maintenance.createBackup()

            try fixture.policy.set(allowed: false, scope: scope)
            XCTAssertFalse(try fixture.allows(fixture.project))
            let plan = try maintenance.restorePlan(backupID: backup.backupID)
            _ = try maintenance.restore(backupID: backup.backupID, confirmationToken: plan.confirmationToken)

            let reopened = SQLiteStateStore(configuration: fixture.store.configuration)
            let restoredPolicy = ClusterSecretPolicyRepository(store: reopened)
            XCTAssertFalse(try restoredPolicy.allowsWorker(fixture.worker, projectUUID: fixture.project, now: fixture.now))
            XCTAssertThrowsError(try restoredPolicy.set(allowed: true, scope: scope)) {
                XCTAssertEqual($0 as? ClusterSecretPolicyError, .targetUnavailable)
            }
            XCTAssertTrue(try reopened.withValidatedConnection(readOnly: true) {
                try $0.query("SELECT 1 FROM cluster_secret_policy")
            }.isEmpty)
        }
    }

    private func withPolicy(_ body: (Fixture) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hostwright-secret-policy-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SQLiteStateStore(path: root.appendingPathComponent("state.sqlite").path)
        try body(Fixture(store: store))
    }
}

private struct Fixture {
    let store: SQLiteStateStore
    let worker = UUID()
    let project = UUID()
    let otherProject = UUID()
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    var policy: ClusterSecretPolicyRepository { .init(store: store) }

    init(store: SQLiteStateStore) throws {
        self.store = store
        try store.migrate()
        _ = try ClusterControlIdentityRepository(store: store).initialize(
            productVersion: "0.0.3", hasPersistedCredentials: { false }, recover: { _, _ in nil }
        ) { cluster, control in
            try ClusterControlCertificate(clusterUUID: cluster, nodeUUID: control, generation: 1, authorityDER: Data([1, 2, 3]))
        }
        try exec("""
            INSERT INTO cluster_nodes (
                node_uuid, name, address, condition, versions_json, certificate_generation, leaf_expires_at_ms,
                server_certificate_sha256, client_certificate_sha256
            ) VALUES (?, 'build-worker', '192.0.2.2:8443', 'Ready', '{}', 1, ?, ?, ?)
            """, [.text(worker.uuidString.lowercased()),
                  .int64(Int64(now.addingTimeInterval(60).timeIntervalSince1970 * 1_000)),
                  .text(String(repeating: "a", count: 64)), .text(String(repeating: "b", count: 64))])
        for (id, name) in [(project, "build"), (otherProject, "other")] {
            let timestamp = ISO8601DateFormatter().string(from: now)
            try store.desiredStates.registerProjectForAdmission(StateProjectRecord(
                id: "project-\(name)", name: name, manifestPath: nil, manifestHash: String(repeating: "c", count: 64),
                createdAt: timestamp, updatedAt: timestamp, resourceUUID: id.uuidString.lowercased(),
                manifestVersion: HostwrightContractVersions.manifest,
                mutationProvider: RuntimeProviderID.appleContainerCLI.rawValue, providerGeneration: 1
            ))
        }
    }

    func allows(_ uuid: UUID) throws -> Bool {
        try policy.allowsWorker(worker, projectUUID: uuid, now: now)
    }

    func exec(_ sql: String, _ bindings: [SQLiteValue] = []) throws {
        try store.withValidatedConnection { try $0.run(sql, bindings: bindings) }
    }
}
