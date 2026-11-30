import Foundation
import HostwrightHealth
import XCTest
@testable import HostwrightCLI
@testable import HostwrightState

final class WorkerSleepDoctorTests: XCTestCase {
    func testDoctorProbesSystemSleepOnlyForEnrolledWorker() throws {
        try withCLITestDatabase(prefix: "hostwright-worker-doctor") { path in
            let store = try prepareStore(path)
            try assertStandalone(doctorChecks(path))
            try store.migrate()
            try assertStandalone(doctorChecks(path))

            let cluster = UUID().uuidString.lowercased()
            let worker = UUID().uuidString.lowercased()
            try store.withValidatedConnection { connection in
                try connection.run(
                    """
                    INSERT INTO cluster_membership (
                        singleton, cluster_uuid, node_uuid, control_node_uuid, ca_certificate_sha256,
                        certificate_generation, membership_epoch, credential_owner_uuid,
                        server_certificate_sha256, client_certificate_sha256, leaf_expires_at_ms, ca_der_base64
                    ) VALUES (1, ?, ?, ?, ?, 1, 1, ?, ?, ?, ?, ?)
                    """, bindings: [
                        .text(cluster), .text(worker), .text(UUID().uuidString.lowercased()),
                        .text(String(repeating: "a", count: 64)), .text(UUID().uuidString.lowercased()),
                        .text(String(repeating: "b", count: 64)), .text(String(repeating: "c", count: 64)),
                        .int64(1_900_000_000_000), .text(Data([0x30, 0x00, 0x00]).base64EncodedString())
                    ]
                )
            }
            let paths = try store.configuration.maintenancePaths()
            for lock in [paths.accessLockPath, paths.accessLockPath + ".writer"] {
                if FileManager.default.fileExists(atPath: lock) {
                    try FileManager.default.removeItem(atPath: lock)
                }
            }
            let status = DoctorSystemProbe.workerSleepStatus()
            let enrolled = try doctorChecks(path)
            let sleep = try XCTUnwrap(enrolled.first { $0["identifier"] == "workerSystemSleep" })
            XCTAssertEqual(sleep["status"], status == .disabled ? "ready" : "degraded")
            switch status {
            case .enabled: XCTAssertTrue(sleep["message"]?.contains("is enabled") == true)
            case .disabled: XCTAssertTrue(sleep["message"]?.contains("is disabled") == true)
            case .unavailable: XCTAssertTrue(sleep["message"]?.contains("could not be read") == true)
            }
            XCTAssertEqual(sleep["remediation"] == nil, status == .disabled)
            XCTAssertFalse(enrolled.contains { $0["identifier"] == "manifestPresence" })

            try store.withValidatedConnection { connection in
                try connection.run(
                    """
                    INSERT INTO cluster_worker_reset (singleton, reset_uuid, cluster_uuid, node_uuid, plan_sha256)
                    VALUES (1, ?, ?, ?, ?)
                    """, bindings: [
                        .text(UUID().uuidString.lowercased()), .text(cluster), .text(worker),
                        .text(String(repeating: "d", count: 64))
                    ]
                )
            }
            try assertStandalone(doctorChecks(path))
        }
    }

    func testDoctorKeepsPriorSchemaOnExistingReadOnlyPath() throws {
        try withCLITestDatabase(prefix: "hostwright-worker-doctor-v24") { path in
            let store = try prepareStore(path)
            try MigrationRunner().apply(to: store, throughVersion: 24)
            try assertStandalone(doctorChecks(path))
        }
    }

    private func prepareStore(_ path: String) throws -> SQLiteStateStore {
        let directory = URL(fileURLWithPath: path).deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        return SQLiteStateStore(path: path)
    }

    private func doctorChecks(_ path: String) throws -> [[String: String]] {
        let directory = URL(fileURLWithPath: path).deletingLastPathComponent()
        func fileSet() throws -> [String: Data] {
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            return try Dictionary(uniqueKeysWithValues: files.map { ($0.lastPathComponent, try Data(contentsOf: $0)) })
        }
        let before = try fileSet()
        let result = HostwrightCLI.run(arguments: ["doctor", "--state-db", path, "--json"], environment: .live)
        let after = try fileSet()
        XCTAssertEqual(after, before)
        let output = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.standardOutput.utf8)) as? [String: Any])
        let checks = try XCTUnwrap(output["checks"] as? [[String: Any]])
        return checks.map { $0.compactMapValues { $0 as? String } }
    }

    private func assertStandalone(_ checks: [[String: String]]) {
        XCTAssertTrue(checks.contains { $0["identifier"] == "manifestPresence" })
        XCTAssertFalse(checks.contains { $0["identifier"] == "workerSystemSleep" })
    }
}
