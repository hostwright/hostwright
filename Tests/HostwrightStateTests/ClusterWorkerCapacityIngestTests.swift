import Foundation
import HostwrightCore
import HostwrightScheduler
@testable import HostwrightState
import XCTest

final class ClusterWorkerCapacityIngestTests: XCTestCase {
    func testFreshReportRecordsBothReceiptsAndReplayDoesNotExtendReady() throws {
        try withFixture { fixture in
            let initial = try fixture.report()
            try fixture.record(initial)
            let stored = try XCTUnwrap(fixture.roster.load(nameOrUUID: "worker", now: fixture.now))
            XCTAssertEqual(stored.condition, "Ready")
            XCTAssertEqual(stored.capacityStatus, .current)
            XCTAssertEqual(stored.capacity, initial)
            XCTAssertEqual(stored.lastHeartbeatAtMilliseconds, fixture.stamp)
            XCTAssertEqual(stored.capacityReceivedAtMilliseconds, fixture.stamp)

            try fixture.record(initial, at: 5)
            XCTAssertEqual(try fixture.receipts(), [[String(fixture.stamp), String(fixture.stamp)]])
            XCTAssertEqual(try fixture.conditions(), ["Ready"])

            for report in [
                try fixture.report(pressureGeneration: 2, observedAt: -1),
                try fixture.report(pressureGeneration: 1, observedAt: 1),
                try fixture.report(pressureGeneration: 2, observedAt: 1, cores: 12),
                try fixture.report(pressureGeneration: 2, observedAt: 40),
            ] {
                XCTAssertThrowsError(try fixture.record(report, at: 2)) {
                    XCTAssertEqual($0 as? ClusterNodeReportError, .staleReport)
                }
            }

            let elapsed = fixture.now.addingTimeInterval(30)
            try ClusterHeartbeatRepository(store: fixture.store).refreshConditions(now: elapsed)
            let stale = try XCTUnwrap(fixture.roster.load(nameOrUUID: "worker", now: elapsed))
            XCTAssertEqual(stale.condition, "NotReady")
            XCTAssertEqual(stale.capacityStatus, .stale)

            let updated = try fixture.report(pressureGeneration: 2, observedAt: 32)
            try fixture.record(updated, peer: fixture.peer(leaf: .client(Fixture.client)), at: 31)
            let refreshed = try XCTUnwrap(fixture.roster.load(nameOrUUID: "worker", now: fixture.now.addingTimeInterval(31)))
            XCTAssertEqual(refreshed.condition, "Ready")
            XCTAssertEqual(refreshed.capacityStatus, .current)
            XCTAssertEqual(refreshed.capacity, updated)
            XCTAssertThrowsError(try fixture.record(try fixture.report(pressureGeneration: 3, observedAt: 32), at: 30)) {
                XCTAssertEqual($0 as? ClusterNodeReportError, .staleReport)
            }
            XCTAssertEqual(try fixture.receipts(), [[String(fixture.stamp + 31_000), String(fixture.stamp + 31_000)]])
            XCTAssertEqual(try fixture.conditions(), ["Ready", "NotReady", "Ready"])
        }
    }

    func testCustomGracePersistsTransitionsAndRecoversOnFreshHeartbeat() throws {
        try withFixture { fixture in
            let heartbeat = ClusterHeartbeatRepository(store: fixture.store)
            let policy = try ClusterHeartbeatPolicy(notReadySeconds: 5, unknownSeconds: 20)
            try heartbeat.refreshConditions(policy: policy, now: fixture.now)
            try fixture.record(fixture.report())

            for (elapsed, expected) in [(4.0, "Ready"), (5.0, "NotReady"), (19.0, "NotReady"), (20.0, "Unknown"), (21.0, "Unknown")] {
                let now = fixture.now.addingTimeInterval(elapsed)
                try heartbeat.refreshConditions(now: now)
                XCTAssertEqual(try fixture.roster.load(nameOrUUID: "worker", now: now)?.condition, expected)
            }
            XCTAssertEqual(try fixture.conditions(), ["Ready", "NotReady", "Unknown"])

            try fixture.record(fixture.report(pressureGeneration: 2, observedAt: 22), at: 22)
            XCTAssertEqual(try fixture.roster.load(nameOrUUID: "worker", now: fixture.now.addingTimeInterval(22))?.condition, "Ready")
            XCTAssertEqual(try fixture.conditions(), ["Ready", "NotReady", "Unknown", "Ready"])
        }
    }

    func testEarlierAuthorityGenerationDoesNotKeepAWorkerReady() throws {
        try withFixture { fixture in
            try fixture.record(fixture.report())
            try fixture.store.withValidatedConnection { connection in
                try connection.transaction {
                    try connection.run("UPDATE cluster_identity SET certificate_generation = 2 WHERE singleton = 1")
                    try connection.run("UPDATE cluster_nodes SET certificate_generation = 2 WHERE role = 'control'")
                }
            }
            let now = fixture.now.addingTimeInterval(1)
            try ClusterHeartbeatRepository(store: fixture.store).refreshConditions(now: now)
            let worker = try XCTUnwrap(fixture.roster.load(nameOrUUID: "worker", now: now))
            XCTAssertEqual(worker.condition, "Unknown")
            XCTAssertEqual(worker.capacityStatus, .stale)
            XCTAssertEqual(try fixture.conditions(), ["Ready", "Unknown"])
        }
    }

    func testRechecksExactPeerAndDurableMembershipBeforeWriting() throws {
        try withFixture { fixture in
            let report = try fixture.report()
            let denied = [
                fixture.peer(cluster: UUID()), fixture.peer(node: fixture.control), fixture.peer(generation: 2),
                fixture.peer(authoritySHA256: Fixture.client), fixture.peer(leaf: .client(Fixture.server)),
                fixture.peer(leaf: .server(Fixture.client)),
            ]
            for peer in denied {
                XCTAssertThrowsError(try fixture.record(report, peer: peer))
            }
            XCTAssertThrowsError(try fixture.record(report, authority: .init(
                clusterUUID: fixture.cluster, controlNodeUUID: UUID(), membershipEpoch: fixture.authority.membershipEpoch,
                authorityGeneration: fixture.authority.authorityGeneration, authoritySHA256: fixture.authority.authoritySHA256
            ))) {
                XCTAssertEqual($0 as? ClusterWorkerRemovalError, .staleAuthority)
            }

            try fixture.change("UPDATE cluster_identity SET membership_epoch = 2 WHERE singleton = 1")
            XCTAssertThrowsError(try fixture.record(report)) {
                XCTAssertEqual($0 as? ClusterWorkerRemovalError, .staleAuthority)
            }
            let retained = try XCTUnwrap(ClusterWorkerRemovalRepository(store: fixture.store).controlAuthority())
            let rotated = String(repeating: "a", count: 64)
            try fixture.change("UPDATE cluster_nodes SET server_certificate_sha256 = ? WHERE role = 'worker'", [.text(rotated)])
            XCTAssertThrowsError(try fixture.record(report, authority: retained)) {
                XCTAssertEqual($0 as? ClusterWorkerRemovalError, .workerDenied)
            }
            let active = fixture.peer(leaf: .server(rotated))
            try fixture.change("UPDATE cluster_nodes SET requires_reauthorization = 1 WHERE role = 'worker'")
            XCTAssertThrowsError(try fixture.record(report, peer: active, authority: retained))
            try fixture.change("UPDATE cluster_nodes SET requires_reauthorization = 0 WHERE role = 'worker'")
            try fixture.change("UPDATE cluster_identity SET recovery_hold = 1 WHERE singleton = 1")
            XCTAssertThrowsError(try fixture.record(report, peer: active, authority: retained)) {
                XCTAssertEqual($0 as? ClusterWorkerRemovalError, .controlUnavailable)
            }
            try fixture.change("UPDATE cluster_identity SET recovery_hold = 0 WHERE singleton = 1")
            XCTAssertThrowsError(try fixture.record(try fixture.report(observedAt: 60), peer: active, authority: retained, at: 60)) {
                XCTAssertEqual($0 as? ClusterWorkerRemovalError, .workerDenied)
            }

            XCTAssertEqual(try fixture.receipts(), [[nil, nil]])
            XCTAssertEqual(try fixture.conditions(), [])
            try fixture.record(report, peer: active, authority: retained)
            _ = try ClusterWorkerRemovalRepository(store: fixture.store).revokeWorker(
                fixture.worker, authority: retained, operationUUID: UUID(), now: fixture.now
            )
            let current = try XCTUnwrap(ClusterWorkerRemovalRepository(store: fixture.store).controlAuthority())
            XCTAssertThrowsError(try fixture.record(try fixture.report(pressureGeneration: 2, observedAt: 1),
                                                     peer: active, authority: current, at: 1)) {
                XCTAssertEqual($0 as? ClusterWorkerRemovalError, .workerDenied)
            }
            XCTAssertEqual(try fixture.receipts(), [[nil, nil]])
            XCTAssertEqual(try fixture.roster.load(nameOrUUID: "worker", now: fixture.now)?.condition, "Revoked")
        }
    }

    func testLegacyCapacityPreservesVersionSkewAndMatchingReleaseRestoresReadiness() throws {
        try withFixture { fixture in
            try fixture.change("UPDATE cluster_nodes SET condition = 'VersionSkew', versions_json = '{\"product\":\"0.0.1\"}' WHERE role = 'worker'")
            try fixture.record(try fixture.report(productVersion: nil))
            let status = try XCTUnwrap(fixture.roster.load(nameOrUUID: "worker", now: fixture.now))
            XCTAssertEqual(status.condition, "VersionSkew")
            XCTAssertEqual(status.capacityStatus, .current)
            XCTAssertEqual(try fixture.conditions(), [])
            XCTAssertEqual(try fixture.query("SELECT versions_json FROM cluster_nodes WHERE role = 'worker'"), [["{\"product\":\"0.0.1\"}"]])
            let matched = try fixture.report(pressureGeneration: 2, observedAt: 1)
            try fixture.record(matched, at: 1)
            XCTAssertEqual(try fixture.roster.load(nameOrUUID: "worker", now: fixture.now.addingTimeInterval(1))?.condition, "Ready")
            XCTAssertEqual(try fixture.conditions(), ["Ready"])
        }
    }

    func testFailureToRecordReadyEventRollsBackHeartbeatAndCapacity() throws {
        try withFixture { fixture in
            try fixture.change("""
                CREATE TRIGGER refuse_condition_event BEFORE INSERT ON event_ledger
                WHEN NEW.type = 'cluster.node.condition-changed'
                BEGIN SELECT RAISE(ABORT, 'condition event refused'); END
                """)
            let report = try fixture.report()
            XCTAssertThrowsError(try fixture.record(report)) { error in
                XCTAssertTrue(String(describing: error).contains("condition event refused"))
            }
            XCTAssertEqual(try fixture.receipts(), [[nil, nil]])
            let unchanged = try XCTUnwrap(fixture.roster.load(nameOrUUID: "worker", now: fixture.now))
            XCTAssertEqual(unchanged.condition, "Unknown")
            XCTAssertEqual(unchanged.capacityStatus, .unavailable)
            XCTAssertNil(unchanged.capacity)
            XCTAssertEqual(try fixture.conditions(), [])

            try fixture.change("DROP TRIGGER refuse_condition_event")
            try fixture.record(report)
            XCTAssertEqual(try fixture.conditions(), ["Ready"])
        }
    }

    private func withFixture(_ run: (Fixture) throws -> Void) throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("worker-capacity-\(UUID())")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: home) }
        try run(Fixture(store: SQLiteStateStore(path: home.appendingPathComponent("state.sqlite").path)))
    }

    private struct Fixture {
        static let server = String(repeating: "b", count: 64)
        static let client = String(repeating: "c", count: 64)

        let store: SQLiteStateStore
        let authority: ClusterWorkerRemovalAuthority
        let worker = UUID()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let stamp: Int64 = 1_800_000_000_000

        var cluster: UUID { authority.clusterUUID }
        var control: UUID { authority.controlNodeUUID }
        var roster: ClusterNodeRepository { ClusterNodeRepository(store: store) }

        init(store: SQLiteStateStore) throws {
            self.store = store
            try store.migrate()
            _ = try ClusterControlIdentityRepository(store: store).initialize(
                productVersion: "0.0.2", hasPersistedCredentials: { false }, recover: { _, _ in nil },
                create: { cluster, node in
                    try ClusterControlCertificate(clusterUUID: cluster, nodeUUID: node, generation: 1, authorityDER: Data([1, 2, 3]))
                }
            )
            authority = try XCTUnwrap(ClusterWorkerRemovalRepository(store: store).controlAuthority())
            try change("""
                INSERT INTO cluster_nodes (node_uuid, name, role, condition, versions_json, address, certificate_generation,
                    leaf_expires_at_ms, server_certificate_sha256, client_certificate_sha256)
                VALUES (?, 'worker', 'worker', 'Unknown', '{}', '192.0.2.10:4431', 1, ?, ?, ?)
                """, [.text(worker.uuidString.lowercased()), .int64(stamp + 60_000), .text(Self.server), .text(Self.client)])
        }

        func peer(
            cluster: UUID? = nil, node: UUID? = nil, generation: Int64 = 1, authoritySHA256: String? = nil,
            leaf: ClusterWorkerRemovalRepository.PresentedLeaf = .server(Self.server)
        ) -> ClusterNodeRepository.AuthenticatedWorker {
            .init(clusterUUID: cluster ?? self.cluster, nodeUUID: node ?? worker, certificateGeneration: generation,
                  authoritySHA256: authoritySHA256 ?? authority.authoritySHA256, presentedLeaf: leaf)
        }

        func report(
            pressureGeneration: Int64 = 1, observedAt: TimeInterval = 0, cores: Int64 = 8,
            productVersion: String? = HostwrightIdentity.version
        ) throws -> ClusterNodeCapacityReport {
            let formatter = ISO8601DateFormatter()
            let capacity = try SchedulerNodeCapacitySnapshot(
                nodeID: worker, capacity: ResourceVector(["cpu": cores, "memory": 4_294_967_296]),
                generation: 1, observedAt: formatter.string(from: now)
            )
            let pressure = try SchedulerHostPressureRecord(
                nodeID: worker, posture: SchedulerHostPosture(), generation: pressureGeneration,
                observedAt: formatter.string(from: now.addingTimeInterval(observedAt)), evidenceDigest: String(repeating: "d", count: 64),
                policyState: SchedulerHostPressurePolicyState(
                    version: SchedulerHostPressurePolicyState.currentVersion, reasonCodes: [.allowed],
                    nextHysteresisState: SchedulerHostPressureHysteresisState(
                        posture: .allowed, consecutiveClearObservations: 0, version: SchedulerHostPressurePolicyState.currentVersion
                    )
                )
            )
            return try ClusterNodeCapacityReport(capacity: capacity, pressure: pressure, productVersion: productVersion)
        }

        func record(
            _ report: ClusterNodeCapacityReport, peer: ClusterNodeRepository.AuthenticatedWorker? = nil,
            authority: ClusterWorkerRemovalAuthority? = nil, at offset: TimeInterval = 0
        ) throws {
            try roster.recordWorkerReport(
                report, authenticatedWorker: peer ?? self.peer(), authority: authority ?? self.authority, now: now.addingTimeInterval(offset)
            )
        }

        func change(_ sql: String, _ values: [SQLiteValue] = []) throws {
            try store.withValidatedConnection { try $0.run(sql, bindings: values) }
        }

        func query(_ sql: String, _ values: [SQLiteValue] = []) throws -> [[String?]] {
            try store.withValidatedConnection(readOnly: true) { try $0.query(sql, bindings: values) }
        }

        func receipts() throws -> [[String?]] {
            try query("SELECT last_heartbeat_at_ms, capacity_received_at_ms FROM cluster_nodes WHERE role = 'worker'")
        }

        func conditions() throws -> [String] {
            try query("""
                SELECT json_extract(payload_json_redacted, '$.nodeCondition') FROM event_ledger
                WHERE type = 'cluster.node.condition-changed' AND json_extract(payload_json_redacted, '$.nodeUUID') = ?
                ORDER BY rowid
                """, [.text(worker.uuidString.lowercased())]).compactMap { $0[0] }
        }
    }
}
