import CryptoKit
import Foundation
import HostwrightControlPlane
import HostwrightCore
import HostwrightObservability

package struct ClusterRemoteEventRepository: Sendable {
    private static let retainedColumns = """
        received_sequence, event_id, event_sha256, cursor,
        CASE WHEN length(CAST(payload_json_redacted AS BLOB)) <= 16384 THEN payload_json_redacted END
        """
    private let store: SQLiteStateStore

    package init(store: SQLiteStateStore) { self.store = store }

    package func retainedPage(node: UUID, after token: String?, pageSize: Int) throws -> HostwrightEventStreamPage {
        guard (1...ClusterRemoteEventPage.maximumEvents).contains(pageSize) else {
            throw HostwrightEventStreamError.invalidFilter("Worker event page size must be between 1 and \(ClusterRemoteEventPage.maximumEvents).")
        }
        let requested = try token.map(HostwrightEventCursor.init(token:))
        let key = Self.key(node)
        return try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                guard try connection.query("""
                    SELECT 1 FROM cluster_identity AS identity
                    JOIN cluster_nodes AS control ON control.node_uuid = identity.control_node_uuid
                        AND control.role = 'control' AND control.revoked_at_ms IS NULL
                        AND control.certificate_generation = identity.certificate_generation
                    JOIN cluster_nodes AS worker ON worker.node_uuid = ? AND worker.role = 'worker'
                    WHERE identity.singleton = 1
                    """, bindings: [key]) == [["1"]] else { throw ClusterRemoteEventError.unauthorizedNode }

                var sequence: Int64 = 0
                var gap = false
                if let requested {
                    if let row = try connection.query("""
                        SELECT \(Self.retainedColumns) FROM cluster_remote_events WHERE node_uuid = ? AND event_id = ?
                        """, bindings: [key, .text(requested.eventID)]).first {
                        let anchor = try retainedRecord(row, node: node)
                        guard anchor.cursor == requested.token else { throw ClusterRemoteEventError.eventDigestMismatch }
                        sequence = Int64(anchor.position)
                    } else {
                        gap = true
                    }
                }
                let rows = try connection.query("""
                    SELECT \(Self.retainedColumns) FROM cluster_remote_events WHERE node_uuid = ? AND received_sequence > ?
                    ORDER BY received_sequence ASC LIMIT ?
                    """, bindings: [key, .int64(sequence), .int(pageSize + 1)])
                let events = try rows.prefix(pageSize).map { try retainedRecord($0, node: node) }
                var retentionGap: HostwrightEventRetentionGap?
                if gap, let requested {
                    let last = try connection.query("""
                        SELECT \(Self.retainedColumns) FROM cluster_remote_events WHERE node_uuid = ?
                        ORDER BY received_sequence DESC LIMIT 1
                        """, bindings: [key]).first.map { try retainedRecord($0, node: node) }
                    retentionGap = HostwrightEventRetentionGap(
                        requestedCursor: requested.token, earliestAvailableCursor: events.first?.cursor, latestAvailableCursor: last?.cursor
                    )
                }
                return HostwrightEventStreamPage(
                    status: gap ? .retentionGap : .ready, events: events,
                    nextCursor: events.last?.cursor ?? (gap ? nil : requested?.token),
                    moreAvailable: rows.count > pageSize, retentionGap: retentionGap
                )
            }
        }
    }

    private func retainedRecord(_ row: [String?], node: UUID) throws -> HostwrightEventStreamRecord {
        guard let position = row[0].flatMap(Int64.init), position > 0,
              let cursor = row[3], let payload = row[4],
              let event = try? JSONDecoder().decode(ClusterRemoteEvent.self, from: Data(payload.utf8)),
              event.cursor == cursor, (try? ControlPlaneCanonicalJSON.encode(event)) == Data(payload.utf8),
              let anchor = try? HostwrightEventCursor(token: cursor), anchor.eventID == row[1],
              anchor.eventSHA256 == row[2], let record = try? event.verifiedRecord(node: node) else {
            throw ClusterRemoteEventError.eventDigestMismatch
        }
        return try HostwrightEventStreamRecord(position: UInt64(position), event: record)
    }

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
        _ page: ClusterRemoteEventPage, node: UUID, authority: ClusterWorkerRemovalAuthority, serverSHA256: String,
        operation: ClusterOperationContext = .init(), now: Date? = nil
    ) throws -> String? {
        let records = try page.verifiedRecords(node: node)
        let bytes = try ControlPlaneCanonicalJSON.encode(page)
        guard bytes.count <= ClusterRemoteEventPage.maximumEncodedBytes else { throw ClusterRemoteEventError.invalidPage }
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let updatesCursor = !page.events.isEmpty || page.retentionGap
        return try store.withValidatedConnection(readOnly: !updatesCursor) { connection in
            try connection.transaction {
                try requireWorker(node, authority: authority, serverSHA256: serverSHA256, now: now ?? Date(), on: connection)
                let prior = try position(node, on: connection)
                if updatesCursor, prior?.digest == digest {
                    _ = try retainedSequence(node: node, cursor: prior?.cursor, on: connection)
                    return prior?.cursor
                }
                guard prior?.cursor == page.requestedCursor else { throw ClusterRemoteEventError.cursorConflict }
                let retained = try retainedSequence(node: node, cursor: page.requestedCursor, on: connection)
                guard updatesCursor else { return prior?.cursor }
                var sequence = page.retentionGap ? 0 : retained
                for (event, record) in zip(page.events, records) {
                    sequence = try mirror(event, id: record.id, node: node, after: sequence, on: connection)
                }
                if page.retentionGap, let requested = page.requestedCursor {
                    try notice(.eventRetentionGap, node: node, scope: requested, operation: operation, on: connection)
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
        node: UUID, expectedCursor: String?, authority: ClusterWorkerRemovalAuthority, serverSHA256: String,
        operation: ClusterOperationContext = .init(), now: Date? = nil
    ) throws {
        _ = try expectedCursor.map(HostwrightEventCursor.init(token:))
        try store.withValidatedConnection { connection in
            try connection.transaction {
                try requireWorker(node, authority: authority, serverSHA256: serverSHA256, now: now ?? Date(), on: connection)
                guard try position(node, on: connection)?.cursor == expectedCursor else {
                    throw ClusterRemoteEventError.cursorConflict
                }
                try notice(.eventIntegrityMismatch, node: node, scope: expectedCursor ?? HostwrightEventCursor.beginning,
                           operation: operation, on: connection)
            }
        }
    }

    package func recordWorkerNotice(
        _ kind: ClusterEventKind, node: UUID, cursor: String?, operation: ClusterOperationContext
    ) throws {
        guard kind == .eventRetentionGap || kind == .eventIntegrityMismatch else { throw ClusterRemoteEventError.invalidEvent }
        let scope = "\(operation.clusterOperationUUID.uuidString.lowercased()):\(cursor ?? HostwrightEventCursor.beginning)"
        try store.withValidatedConnection { connection in
            try connection.transaction {
                try ClusterRemoteEventPage.requireWorker(node: node, on: connection)
                try notice(kind, node: node, scope: scope, operation: operation, on: connection)
            }
        }
    }

    private func retainedSequence(node: UUID, cursor: String?, on connection: SQLiteConnection) throws -> Int64 {
        guard let cursor else { return 0 }
        let anchor = try HostwrightEventCursor(token: cursor)
        let rows = try connection.query("""
            SELECT \(Self.retainedColumns) FROM cluster_remote_events WHERE node_uuid = ? AND event_id = ? AND cursor = ?
            """, bindings: [Self.key(node), .text(anchor.eventID), .text(cursor)])
        guard let row = rows.first else { throw ClusterRemoteEventError.eventDigestMismatch }
        return Int64(try retainedRecord(row, node: node).position)
    }

    private func mirror(
        _ event: ClusterRemoteEvent, id: String, node: UUID, after previous: Int64, on connection: SQLiteConnection
    ) throws -> Int64 {
        let anchor = try HostwrightEventCursor(token: event.cursor)
        let payload = String(decoding: try ControlPlaneCanonicalJSON.encode(event), as: UTF8.self)
        if let prior = try connection.query("""
            SELECT received_sequence, event_sha256, cursor, payload_json_redacted
            FROM cluster_remote_events WHERE node_uuid = ? AND event_id = ?
            """, bindings: [Self.key(node), .text(id)]).first {
            guard let raw = prior[0], let sequence = Int64(raw), sequence > previous,
                  Array(prior.dropFirst()) == [anchor.eventSHA256, event.cursor, payload] else {
                throw ClusterRemoteEventError.eventConflict
            }
            return sequence
        }
        let inserted = try connection.query("""
            INSERT INTO cluster_remote_events (node_uuid, event_id, event_sha256, cursor, payload_json_redacted)
            VALUES (?, ?, ?, ?, ?) RETURNING received_sequence
            """, bindings: [Self.key(node), .text(id), .text(anchor.eventSHA256), .text(event.cursor), .text(payload)])
        guard let raw = inserted.first?.first ?? nil, let sequence = Int64(raw), sequence > previous else {
            throw ClusterRemoteEventError.eventConflict
        }
        return sequence
    }

    private func notice(
        _ kind: ClusterEventKind, node: UUID, scope: String, operation: ClusterOperationContext, on connection: SQLiteConnection
    ) throws {
        let id = HostwrightResourceUUID.legacy(kind: "cluster-event-copy-notice", identifier: "\(kind.rawValue):\(node.uuidString):\(scope)")
        guard try connection.query("SELECT 1 FROM event_ledger WHERE id = ?", bindings: [.text(id)]).isEmpty else { return }
        let event = try EventLedger.clusterRecord(kind, operation: operation, nodeUUID: node, severity: .warning, eventID: id)
        try EventLedger.insert(event.redacted(), on: connection)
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
