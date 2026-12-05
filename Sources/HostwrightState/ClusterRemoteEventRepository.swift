import Crypto
import Foundation
import HostwrightControlPlane
import HostwrightCore
import HostwrightObservability

package struct ClusterRemoteEventRepository: Sendable {
    private let store: SQLiteStateStore

    package init(store: SQLiteStateStore) { self.store = store }

    package func cursor(node: UUID, authority: ClusterWorkerRemovalAuthority, serverSHA256: String, now: Date? = nil) throws -> String? {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try requireWorker(node, authority: authority, serverSHA256: serverSHA256, now: now ?? Date(), on: connection)
                return try position(node, on: connection)?.cursor
            }
        }
    }

    @discardableResult
    package func receive(
        _ page: ClusterRemoteEventPage, node: UUID, authority: ClusterWorkerRemovalAuthority, serverSHA256: String, now: Date? = nil
    ) throws -> String? {
        let records = try page.verifiedRecords(node: node)
        let bytes = try ControlPlaneCanonicalJSON.encode(page)
        guard bytes.count <= ClusterRemoteEventPage.maximumEncodedBytes else { throw ClusterRemoteEventError.invalidPage }
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        if page.events.isEmpty && !page.retentionGap {
            let current = try cursor(node: node, authority: authority, serverSHA256: serverSHA256, now: now)
            guard current == page.requestedCursor else { throw ClusterRemoteEventError.cursorConflict }
            return current
        }
        return try store.withValidatedConnection { connection in
            try connection.transaction {
                try requireWorker(node, authority: authority, serverSHA256: serverSHA256, now: now ?? Date(), on: connection)
                let prior = try position(node, on: connection)
                if prior?.digest == digest { return prior?.cursor }
                guard prior?.cursor == page.requestedCursor else { throw ClusterRemoteEventError.cursorConflict }
                for (event, record) in zip(page.events, records) {
                    try mirror(event, id: record.id, node: node, on: connection)
                }
                if page.retentionGap, let requested = page.requestedCursor {
                    try notice(.eventRetentionGap, node: node, cursor: requested, on: connection)
                }
                try connection.run("""
                    INSERT INTO cluster_remote_event_cursors (node_uuid, cursor, last_page_sha256) VALUES (?, ?, ?)
                    ON CONFLICT(node_uuid) DO UPDATE SET cursor = excluded.cursor, last_page_sha256 = excluded.last_page_sha256
                    """, bindings: [Self.key(node), optionalText(page.nextCursor), .text(digest)])
                return page.nextCursor
            }
        }
    }

    package func recordIntegrityMismatch(
        node: UUID, expectedCursor: String?, authority: ClusterWorkerRemovalAuthority, serverSHA256: String, now: Date? = nil
    ) throws {
        _ = try expectedCursor.map(HostwrightEventCursor.init(token:))
        try store.withValidatedConnection { connection in
            try connection.transaction {
                try requireWorker(node, authority: authority, serverSHA256: serverSHA256, now: now ?? Date(), on: connection)
                guard try position(node, on: connection)?.cursor == expectedCursor else {
                    throw ClusterRemoteEventError.cursorConflict
                }
                try notice(.eventIntegrityMismatch, node: node, cursor: expectedCursor ?? HostwrightEventCursor.beginning, on: connection)
            }
        }
    }

    private func mirror(_ event: ClusterRemoteEvent, id: String, node: UUID, on connection: SQLiteConnection) throws {
        let anchor = try HostwrightEventCursor(token: event.cursor)
        let payload = String(decoding: try ControlPlaneCanonicalJSON.encode(event), as: UTF8.self)
        if let prior = try connection.query("""
            SELECT event_sha256, cursor, payload_json_redacted FROM cluster_remote_events WHERE node_uuid = ? AND event_id = ?
            """, bindings: [Self.key(node), .text(id)]).first {
            guard prior == [anchor.eventSHA256, event.cursor, payload] else { throw ClusterRemoteEventError.eventConflict }
            return
        }
        try connection.run("""
            INSERT INTO cluster_remote_events (node_uuid, event_id, event_sha256, cursor, payload_json_redacted)
            VALUES (?, ?, ?, ?, ?)
            """, bindings: [Self.key(node), .text(id), .text(anchor.eventSHA256), .text(event.cursor), .text(payload)])
    }

    private func notice(_ kind: ClusterEventKind, node: UUID, cursor: String, on connection: SQLiteConnection) throws {
        let id = HostwrightResourceUUID.legacy(kind: "cluster-event-copy-notice", identifier: "\(kind.rawValue):\(node.uuidString):\(cursor)")
        guard try connection.query("SELECT 1 FROM event_ledger WHERE id = ?", bindings: [.text(id)]).isEmpty else { return }
        let event = try EventLedger.clusterRecord(kind, operation: ClusterOperationContext(), nodeUUID: node, severity: .warning).redacted()
        try EventLedger.insert(EventRecord(
            id: id, timestamp: event.timestamp, severity: event.severity, type: event.type, source: event.source,
            projectID: nil, serviceName: nil, runtimeAdapter: nil, message: event.message, payloadJSONRedacted: event.payloadJSONRedacted
        ), on: connection)
    }

    private func position(_ node: UUID, on connection: SQLiteConnection) throws -> (cursor: String?, digest: String)? {
        guard let row = try connection.query("""
            SELECT cursor, last_page_sha256 FROM cluster_remote_event_cursors WHERE node_uuid = ?
            """, bindings: [Self.key(node)]).first else { return nil }
        guard let digest = row[1] else { throw ClusterRemoteEventError.invalidPage }
        return (row[0], digest)
    }

    private func requireWorker(
        _ node: UUID, authority: ClusterWorkerRemovalAuthority, serverSHA256: String, now: Date, on connection: SQLiteConnection
    ) throws {
        guard let timestamp = ClusterNodeRepository.milliseconds(now) else { throw ClusterRemoteEventError.unauthorizedNode }
        try ClusterWorkerRemovalRepository.requireActiveWorker(
            node, authority: authority, presentedLeaf: .server(serverSHA256), nowMilliseconds: timestamp, on: connection
        )
    }

    private static func key(_ node: UUID) -> SQLiteValue { .text(node.uuidString.lowercased()) }
}
