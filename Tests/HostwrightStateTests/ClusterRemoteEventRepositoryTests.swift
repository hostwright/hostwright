import Foundation
import HostwrightControlPlane
import HostwrightCore
import HostwrightObservability
@testable import HostwrightState
import XCTest

final class ClusterRemoteEventRepositoryTests: XCTestCase {
    func testRetainsNamesOnlyWorkerRevocationUnderTheOriginalOperation() throws {
        try withFixture { fixture in
            let worker = try fixture.worker()
            let operation = UUID()
            try worker.store.events.appendClusterEvent(.secretRevoked,
                operation: .init(clusterOperationUUID: operation), nodeUUID: worker.node, name: "API_TOKEN")
            let page = try worker.read()
            let record = try XCTUnwrap(page.verifiedRecords(node: worker.node).first)
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(record.payloadJSONRedacted.utf8)) as? [String: String])
            XCTAssertEqual(Set(payload.keys), ["clusterOperationUUID", "nodeUUID", "name"])
            XCTAssertEqual(payload["name"], "API_TOKEN")
            XCTAssertEqual(payload["clusterOperationUUID"].flatMap(UUID.init(uuidString:)), operation)
            XCTAssertThrowsError(try page.verifiedRecords(node: UUID()))
            XCTAssertEqual(try fixture.receive(page, from: worker), page.nextCursor)
            XCTAssertEqual(try fixture.receive(page, from: worker), page.nextCursor)
            let retained = try fixture.repository.retainedPage(node: worker.node, after: nil, pageSize: 8)
            XCTAssertEqual(retained.events.map(\.clusterOperationUUID), [operation])
        }
    }

    func testPlanningRefusalSharesTheOperationAndDeduplicatesOnEachLedger() throws {
        try withFixture { fixture in
            let worker = try fixture.worker()
            let operation = UUID()
            for ledger in [fixture.store.events, worker.store.events] {
                for _ in 0..<2 {
                    try ledger.recordClusterPlanningRefusal(operation: operation, worker: worker.node, reason: .insufficientCapacity)
                }
                let refusals = try ledger.loadAll().filter { $0.type == ClusterEventKind.assignmentRefused.rawValue }
                XCTAssertEqual(refusals.count, 1)
                let event = try XCTUnwrap(refusals.first)
                let payload = try XCTUnwrap(ClusterEventPayload.decode(event))
                XCTAssertEqual(payload.clusterOperationUUID, operation)
                XCTAssertEqual(payload.nodeUUID, worker.node)
                XCTAssertEqual(payload.assignmentRefusal, .insufficientCapacity)
            }
            let page = try worker.read()
            XCTAssertEqual(page.events.count, 1)
            _ = try fixture.receive(page, from: worker)
            let retained = try fixture.repository.retainedPage(node: worker.node, after: nil, pageSize: 1)
            XCTAssertEqual(retained.events.map(\.clusterOperationUUID), [operation])
        }
    }

    func testRetainedWorkerViewPagesOnlyThatWorkersVerifiedRecordsAfterRemoval() throws {
        try withFixture { fixture in
            let first = try fixture.worker(), second = try fixture.worker()
            let sharedID = UUID().uuidString.lowercased()
            try first.append(id: sharedID)
            let firstBatch = try first.read()
            let firstCursor = try XCTUnwrap(fixture.receive(firstBatch, from: first))
            try second.append(id: sharedID)
            let secondCursor = try XCTUnwrap(fixture.receive(second.read(), from: second))
            try first.append()
            let lastCursor = try XCTUnwrap(fixture.receive(first.read(after: firstCursor), from: first))
            try fixture.store.withValidatedConnection { connection in
                try connection.run("UPDATE cluster_nodes SET revoked_at_ms = 42, condition = 'Revoked' WHERE node_uuid = ?",
                                   bindings: [.text(first.node.uuidString.lowercased())])
            }

            let freshReader = ClusterRemoteEventRepository(store: SQLiteStateStore(path: fixture.store.configuration.databasePath))
            let firstPage = try freshReader.retainedPage(node: first.node, after: nil, pageSize: 1)
            XCTAssertEqual(firstPage.events.map(\.cursor), [firstCursor])
            XCTAssertNotNil(firstPage.events.first?.clusterOperationUUID)
            XCTAssertTrue(firstPage.moreAvailable)
            let next = try freshReader.retainedPage(node: first.node, after: firstPage.nextCursor, pageSize: 1)
            XCTAssertEqual(next.events.map(\.cursor), [lastCursor])
            XCTAssertFalse(next.moreAvailable)
            let empty = try freshReader.retainedPage(node: first.node, after: next.nextCursor, pageSize: 1)
            XCTAssertTrue(empty.events.isEmpty)
            XCTAssertEqual(empty.nextCursor, lastCursor)
            XCTAssertThrowsError(try freshReader.retainedPage(node: first.node, after: secondCursor, pageSize: 1)) {
                XCTAssertEqual($0 as? ClusterRemoteEventError, .eventDigestMismatch)
            }
            for unknown in [UUID(), fixture.authority.controlNodeUUID] {
                XCTAssertThrowsError(try freshReader.retainedPage(node: unknown, after: nil, pageSize: 1)) {
                    XCTAssertEqual($0 as? ClusterRemoteEventError, .unauthorizedNode)
                }
            }
            XCTAssertEqual(try fixture.query("SELECT count(*) FROM event_ledger"), [["0"]])
        }
    }

    func testRetainedWorkerViewDistinguishesMissingCursorFromCorruptMirror() throws {
        try withFixture { fixture in
            let worker = try fixture.worker()
            try worker.append()
            let copied = try XCTUnwrap(fixture.receive(worker.read(), from: worker))
            let absent = try HostwrightEventCursor(eventID: UUID().uuidString.lowercased(), eventSHA256: worker.leaf).token
            let gap = try fixture.repository.retainedPage(node: worker.node, after: absent, pageSize: 1)
            XCTAssertEqual(gap.status, .retentionGap)
            XCTAssertEqual(gap.retentionGap?.earliestAvailableCursor, copied)
            XCTAssertEqual(gap.retentionGap?.latestAvailableCursor, copied)
            XCTAssertEqual(gap.nextCursor, copied)

            try fixture.store.withValidatedConnection { connection in
                try connection.run("UPDATE cluster_remote_events SET payload_json_redacted = '{}'")
            }
            for cursor in [nil, copied] {
                XCTAssertThrowsError(try fixture.repository.retainedPage(node: worker.node, after: cursor, pageSize: 1)) {
                    XCTAssertEqual($0 as? ClusterRemoteEventError, .eventDigestMismatch)
                }
            }
            XCTAssertEqual(try fixture.cursor(worker), copied)
            XCTAssertEqual(try fixture.query("SELECT count(*) FROM event_ledger"), [["0"]])
        }
    }

    func testRemoteEventsPageAndMirrorIndependentWorkerCursors() throws {
        try withFixture { fixture in
            let first = try fixture.worker()
            let second = try fixture.worker()
            let sharedID = UUID().uuidString.lowercased()
            try first.append(id: sharedID)
            try second.append(id: sharedID)
            try first.store.events.appendClusterEvent(.secretDelivered, operation: ClusterOperationContext(), nodeUUID: first.node, name: "TEST_TOKEN")
            try first.append()
            try first.store.events.append([EventRecord(
                id: "local-only-id", timestamp: "2026-01-01T00:00:00Z", severity: .info, type: "local.test", source: "test",
                projectID: nil, serviceName: nil, runtimeAdapter: nil, message: "token=hidden", payloadJSONRedacted: "{}"
            )])
            let page = try first.read(size: 1)
            XCTAssertTrue(page.moreAvailable)
            XCTAssertEqual(try page.verifiedRecords(node: first.node).map(\.id), [sharedID])
            XCTAssertEqual(try fixture.receive(page, from: first), page.nextCursor)
            XCTAssertEqual(try fixture.receive(page, from: first), page.nextCursor)
            XCTAssertNil(try fixture.cursor(second))

            let other = try second.read()
            XCTAssertEqual(try other.verifiedRecords(node: second.node).map(\.id), [sharedID])
            XCTAssertEqual(try fixture.receive(other, from: second), other.nextCursor)
            let later = try first.read(after: page.nextCursor)
            XCTAssertEqual(later.events.count, 1)
            XCTAssertFalse(later.moreAvailable)
            XCTAssertEqual(later.nextCursor, later.events.first?.cursor)
            XCTAssertFalse(String(describing: later).contains("TEST_TOKEN"))
            XCTAssertEqual(try fixture.receive(later, from: first), later.nextCursor)
            XCTAssertEqual(try fixture.cursor(second), other.nextCursor)
            XCTAssertThrowsError(try fixture.receive(page, from: first)) {
                XCTAssertEqual($0 as? ClusterRemoteEventError, .cursorConflict)
            }

            let empty = try first.read(after: later.nextCursor)
            XCTAssertEqual(empty.nextCursor, later.nextCursor)
            XCTAssertEqual(try fixture.receive(empty, from: first), later.nextCursor)
            XCTAssertEqual(try fixture.query("SELECT count(*) FROM cluster_remote_events"), [["3"]])
            XCTAssertEqual(try fixture.query("SELECT count(*) FROM event_ledger"), [["0"]])
        }
    }

    func testRemoteEventPageCannotRewindCursorOrPartiallyInsertWhenAnEventOverlaps() throws {
        try withFixture { fixture in
            let worker = try fixture.worker()
            try worker.append()
            try worker.append()
            let first = try worker.read()
            let old = try XCTUnwrap(first.events.first)
            let anchor = try XCTUnwrap(fixture.receive(first, from: worker))
            try worker.append()
            let next = try worker.read(after: anchor)
            let fresh = try XCTUnwrap(next.events.first)
            let overlap = ClusterRemoteEventPage(
                nodeUUID: worker.node, requestedCursor: anchor, nextCursor: old.cursor,
                retentionGap: false, moreAvailable: false, events: [fresh, old]
            )

            XCTAssertThrowsError(try fixture.receive(overlap, from: worker)) {
                XCTAssertEqual($0 as? ClusterRemoteEventError, .eventConflict)
            }
            let reopened = ClusterRemoteEventRepository(store: SQLiteStateStore(configuration: fixture.store.configuration))
            XCTAssertEqual(try reopened.cursor(node: worker.node, authority: fixture.authority, serverSHA256: worker.leaf), anchor)
            XCTAssertEqual(try reopened.retainedPage(node: worker.node, after: nil, pageSize: 8).events.map(\.cursor), first.events.map(\.cursor))

            XCTAssertEqual(try reopened.receive(next, node: worker.node, authority: fixture.authority, serverSHA256: worker.leaf), fresh.cursor)
            XCTAssertEqual(try reopened.receive(next, node: worker.node, authority: fixture.authority, serverSHA256: worker.leaf), fresh.cursor)
            XCTAssertEqual(try reopened.retainedPage(node: worker.node, after: nil, pageSize: 8).events.map(\.cursor),
                           first.events.map(\.cursor) + [fresh.cursor])
        }
    }

    func testWorkerPageCannotSkipAMalformedClusterEventBeforeValidEvents() throws {
        try withFixture { fixture in
            let worker = try fixture.worker()
            try worker.append()
            let cursor = try XCTUnwrap(fixture.receive(worker.read(), from: worker))
            try worker.store.events.appendClusterEvent(.assignmentCompleted, operation: ClusterOperationContext(), nodeUUID: UUID())
            let damaged = UUID().uuidString.lowercased()
            try worker.append(id: damaged)
            try worker.append()
            for payload in ["not-json", "{}"] {
                try worker.change("UPDATE event_ledger SET payload_json_redacted = ? WHERE id = ?", [.text(payload), .text(damaged)])
                XCTAssertThrowsError(try worker.read(after: cursor)) {
                    XCTAssertEqual($0 as? ClusterRemoteEventError, .invalidEvent)
                }
                XCTAssertEqual(try fixture.cursor(worker), cursor)
            }
            try worker.change("DELETE FROM event_ledger WHERE id = ?", [.text(damaged)])
            XCTAssertEqual(try worker.read(after: cursor).events.count, 1)
        }
    }

    func testRemoteEventIntakeCannotAdvancePastACorruptSavedAnchor() throws {
        try withFixture { fixture in
            let worker = try fixture.worker()
            try worker.append()
            let first = try worker.read()
            let anchor = try XCTUnwrap(fixture.receive(first, from: worker))
            let saved = try XCTUnwrap(first.events.first)
            let idle = try worker.read(after: anchor)
            XCTAssertTrue(idle.events.isEmpty)
            try worker.append()
            let next = try worker.read(after: anchor)
            let nextCursor = try XCTUnwrap(next.nextCursor)
            try fixture.store.withValidatedConnection { connection in
                try connection.run("""
                    UPDATE cluster_remote_events SET payload_json_redacted = '{}' WHERE node_uuid = ? AND cursor = ?
                    """, bindings: [.text(worker.node.uuidString.lowercased()), .text(anchor)])
            }
            let reopened = ClusterRemoteEventRepository(store: SQLiteStateStore(configuration: fixture.store.configuration))
            for page in [idle, first] {
                XCTAssertThrowsError(try reopened.receive(page, node: worker.node, authority: fixture.authority, serverSHA256: worker.leaf)) {
                    XCTAssertEqual($0 as? ClusterRemoteEventError, .eventDigestMismatch)
                }
            }
            XCTAssertThrowsError(try reopened.receive(next, node: worker.node, authority: fixture.authority, serverSHA256: worker.leaf)) {
                XCTAssertEqual($0 as? ClusterRemoteEventError, .eventDigestMismatch)
            }
            XCTAssertEqual(try reopened.cursor(node: worker.node, authority: fixture.authority, serverSHA256: worker.leaf), anchor)
            XCTAssertEqual(try fixture.query("SELECT count(*) FROM cluster_remote_events"), [["1"]])

            let oldEvent = try HostwrightEventCursor(token: anchor).eventID
            try worker.change("DELETE FROM event_ledger WHERE id = ?", [.text(oldEvent)])
            let gap = try worker.read(after: anchor)
            XCTAssertTrue(gap.retentionGap)
            XCTAssertThrowsError(try reopened.receive(gap, node: worker.node, authority: fixture.authority, serverSHA256: worker.leaf)) {
                XCTAssertEqual($0 as? ClusterRemoteEventError, .eventDigestMismatch)
            }
            XCTAssertEqual(try reopened.cursor(node: worker.node, authority: fixture.authority, serverSHA256: worker.leaf), anchor)
            XCTAssertEqual(try fixture.query("SELECT count(*) FROM cluster_remote_events"), [["1"]])

            let payload = String(decoding: try ControlPlaneCanonicalJSON.encode(saved), as: UTF8.self)
            try fixture.store.withValidatedConnection { connection in
                try connection.run("""
                    UPDATE cluster_remote_events SET payload_json_redacted = ? WHERE node_uuid = ? AND cursor = ?
                    """, bindings: [.text(payload), .text(worker.node.uuidString.lowercased()), .text(anchor)])
            }
            XCTAssertEqual(try reopened.receive(gap, node: worker.node, authority: fixture.authority, serverSHA256: worker.leaf), nextCursor)
            XCTAssertEqual(try reopened.retainedPage(node: worker.node, after: nil, pageSize: 8).events.map(\.cursor), [anchor, nextCursor])
        }
    }

    func testRemoteRetentionGapAllowsForwardOverlapAcrossPagesAndCopiesNewEventsOnce() throws {
        try withFixture { fixture in
            let worker = try fixture.worker()
            try worker.append()
            try worker.append()
            let pruned = UUID().uuidString.lowercased()
            try worker.append(id: pruned)
            let first = try worker.read()
            let anchor = try XCTUnwrap(fixture.receive(first, from: worker))
            try worker.change("DELETE FROM event_ledger WHERE id = ?", [.text(pruned)])
            try worker.append()
            let gap = try worker.read(after: anchor, size: 1)
            XCTAssertTrue(gap.retentionGap)
            XCTAssertTrue(gap.moreAvailable)
            XCTAssertEqual(gap.events.first, first.events.first)
            let resumed = try XCTUnwrap(fixture.receive(gap, from: worker))
            XCTAssertEqual(try fixture.receive(gap, from: worker), resumed)
            let next = try worker.read(after: resumed)
            XCTAssertFalse(next.retentionGap)
            XCTAssertEqual(next.events.first, first.events[1])
            XCTAssertEqual(try fixture.receive(next, from: worker), next.nextCursor)
            XCTAssertEqual(try fixture.receive(next, from: worker), next.nextCursor)
            XCTAssertEqual(try fixture.query("SELECT count(*) FROM cluster_remote_events"), [["4"]])
            XCTAssertEqual(try fixture.query("SELECT type FROM event_ledger"), [["cluster.link.event-retention-gap"]])
        }
    }

    func testRemoteRetentionGapAndDigestMismatchProduceOnlyControllerNotices() throws {
        try withFixture { fixture in
            let worker = try fixture.worker()
            let pruned = UUID().uuidString.lowercased()
            try worker.append(id: pruned)
            let first = try worker.read()
            let cursor = try XCTUnwrap(fixture.receive(first, from: worker))
            try worker.change("DELETE FROM event_ledger WHERE id = ?", [.text(pruned)])
            let retained = UUID().uuidString.lowercased()
            try worker.append(id: retained)
            let gap = try worker.read(after: cursor)
            XCTAssertTrue(gap.retentionGap)
            let resumed = try XCTUnwrap(fixture.receive(gap, from: worker))
            XCTAssertEqual(try fixture.receive(gap, from: worker), resumed)

            try worker.change("UPDATE event_ledger SET timestamp = '2026-01-01T00:00:01Z' WHERE id = ?", [.text(retained)])
            XCTAssertThrowsError(try worker.read(after: resumed)) {
                XCTAssertEqual($0 as? ClusterRemoteEventError, .eventDigestMismatch)
            }
            for _ in 0..<2 {
                try fixture.repository.recordIntegrityMismatch(
                    node: worker.node, expectedCursor: resumed, authority: fixture.authority, serverSHA256: worker.leaf
                )
            }
            XCTAssertEqual(try fixture.cursor(worker), resumed)
            XCTAssertEqual(try fixture.query("SELECT count(*) FROM cluster_remote_events"), [["2"]])
            XCTAssertEqual(try fixture.query("SELECT type FROM event_ledger ORDER BY rowid"), [
                ["cluster.link.event-retention-gap"], ["cluster.link.event-integrity-mismatch"]
            ])
        }
    }

    func testRemoteEventIngestRejectsWrongDigestAndRotatedLeafWithoutAdvancing() throws {
        try withFixture { fixture in
            let worker = try fixture.worker()
            try worker.append()
            let page = try worker.read()
            let event = try XCTUnwrap(page.events.first)
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(event)) as? [String: Any])
            object["timestamp"] = "2026-01-01T00:00:02Z"
            let badEvent = try JSONDecoder().decode(ClusterRemoteEvent.self, from: JSONSerialization.data(withJSONObject: object))
            let badPage = ClusterRemoteEventPage(
                nodeUUID: worker.node, requestedCursor: nil, nextCursor: page.nextCursor, retentionGap: false, moreAvailable: false, events: [badEvent]
            )
            XCTAssertThrowsError(try fixture.receive(badPage, from: worker)) {
                XCTAssertEqual($0 as? ClusterRemoteEventError, .eventDigestMismatch)
            }
            XCTAssertNil(try fixture.cursor(worker))
            let rotated = String(repeating: "e", count: 64)
            try fixture.store.withValidatedConnection { connection in
                try connection.run("UPDATE cluster_nodes SET server_certificate_sha256 = ? WHERE node_uuid = ?",
                                   bindings: [.text(rotated), .text(worker.node.uuidString.lowercased())])
            }
            XCTAssertThrowsError(try fixture.receive(page, from: worker)) {
                XCTAssertEqual($0 as? ClusterWorkerRemovalError, .workerDenied)
            }
            XCTAssertEqual(try fixture.query("SELECT count(*) FROM cluster_remote_events"), [["0"]])
            XCTAssertNil(try fixture.repository.cursor(node: worker.node, authority: fixture.authority, serverSHA256: rotated))
            XCTAssertEqual(try fixture.repository.receive(page, node: worker.node, authority: fixture.authority, serverSHA256: rotated),
                           page.nextCursor)
        }
    }

    private func withFixture(_ run: (Fixture) throws -> Void) throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("cluster-remote-events-\(UUID())")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: home) }
        try run(Fixture(home: home))
    }

    private struct Fixture {
        let home: URL
        let store: SQLiteStateStore
        let authority: ClusterWorkerRemovalAuthority
        var repository: ClusterRemoteEventRepository { .init(store: store) }

        init(home: URL) throws {
            self.home = home
            store = SQLiteStateStore(path: home.appendingPathComponent("control.sqlite").path)
            try store.migrate()
            _ = try ClusterControlIdentityRepository(store: store).initialize(
                productVersion: HostwrightIdentity.version, hasPersistedCredentials: { false }, recover: { _, _ in nil }
            ) { cluster, node in
                try ClusterControlCertificate(clusterUUID: cluster, nodeUUID: node, generation: 1, authorityDER: Data([1]))
            }
            authority = try XCTUnwrap(ClusterWorkerRemovalRepository(store: store).controlAuthority())
        }

        func worker() throws -> Worker {
            let node = UUID()
            let workerHome = home.appendingPathComponent(node.uuidString)
            try FileManager.default.createDirectory(at: workerHome, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let worker = Worker(node: node, store: SQLiteStateStore(path: workerHome.appendingPathComponent("worker.sqlite").path))
            try worker.store.migrate()
            try worker.change("""
                INSERT INTO cluster_membership (
                    singleton, cluster_uuid, node_uuid, control_node_uuid, ca_certificate_sha256, certificate_generation, membership_epoch
                ) VALUES (1, ?, ?, ?, ?, 1, 1)
                """, [authority.clusterUUID, node, authority.controlNodeUUID].map { .text($0.uuidString.lowercased()) }
                    + [.text(authority.authoritySHA256)])
            try store.withValidatedConnection { connection in
                try connection.run("""
                    INSERT INTO cluster_nodes (node_uuid, name, role, address, versions_json, condition, certificate_generation,
                        leaf_expires_at_ms, server_certificate_sha256, client_certificate_sha256)
                    VALUES (?, ?, 'worker', '192.0.2.10:4431', '{}', 'Unknown', 1, ?, ?, ?)
                    """, bindings: [.text(node.uuidString.lowercased()), .text("worker-\(node.uuidString.lowercased())"),
                                    .int64(Int64(Date().timeIntervalSince1970 * 1_000) + 600_000), .text(worker.leaf),
                                    .text(worker.clientLeaf)])
            }
            return worker
        }

        func cursor(_ worker: Worker) throws -> String? {
            try repository.cursor(node: worker.node, authority: authority, serverSHA256: worker.leaf)
        }

        func receive(_ page: ClusterRemoteEventPage, from worker: Worker) throws -> String? {
            try repository.receive(page, node: worker.node, authority: authority, serverSHA256: worker.leaf)
        }

        func query(_ sql: String) throws -> [[String?]] {
            try store.withValidatedConnection(readOnly: true) { try $0.query(sql) }
        }
    }

    private struct Worker {
        let node: UUID
        let store: SQLiteStateStore
        private var compactID: String { node.uuidString.lowercased().replacingOccurrences(of: "-", with: "") }
        var leaf: String { compactID + compactID }
        var clientLeaf: String { compactID + String(repeating: "c", count: 32) }

        func read(after: String? = nil, size: Int = ClusterRemoteEventPage.maximumEvents) throws -> ClusterRemoteEventPage {
            try ClusterRemoteEventPage.readWorker(store: store, node: node, after: after, pageSize: size)
        }

        func append(id: String = UUID().uuidString.lowercased()) throws {
            let event = try EventLedger.clusterRecord(
                .assignmentAccepted, operation: ClusterOperationContext(), nodeUUID: node, timestamp: Date(timeIntervalSince1970: 1_700_000_000)
            )
            try store.events.append([EventRecord(
                id: id, timestamp: event.timestamp, severity: event.severity, type: event.type, source: event.source,
                projectID: nil, serviceName: nil, runtimeAdapter: nil, message: event.message, payloadJSONRedacted: event.payloadJSONRedacted
            )])
        }

        func change(_ sql: String, _ bindings: [SQLiteValue] = []) throws {
            try store.withValidatedConnection { try $0.run(sql, bindings: bindings) }
        }
    }
}
