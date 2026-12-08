import Foundation
import HostwrightObservability

package enum ClusterRemoteEventError: Error, Equatable, Sendable, StateTransactionPreservedError {
    case unauthorizedNode, invalidEvent, invalidPage, cursorConflict, eventConflict, eventDigestMismatch
}

package struct ClusterRemoteEventPage: Codable, Equatable, Sendable {
    package static let maximumEvents = 64
    package static let maximumEncodedBytes = 256 * 1_024

    package let nodeUUID: UUID
    package let requestedCursor: String?
    package let nextCursor: String?
    package let retentionGap: Bool
    package let moreAvailable: Bool
    package let events: [ClusterRemoteEvent]

    package static func readWorker(
        store: SQLiteStateStore, node: UUID, after cursor: String?, pageSize: Int = ClusterRemoteEventPage.maximumEvents
    ) throws -> Self {
        guard (1...maximumEvents).contains(pageSize) else { throw ClusterRemoteEventError.invalidPage }
        let requested = try cursor.map(HostwrightEventCursor.init(token:))
        let nodeKey = SQLiteValue.text(node.uuidString.lowercased())
        let kinds = ClusterRemoteEvent.workerKinds.map(\.rawValue).sorted()
        let placeholders = kinds.map { _ in "?" }.joined(separator: ",")
        let columns = """
            rowid, id, timestamp, severity, type, source, project_id, service_name,
            runtime_adapter, message, payload_json_redacted
            """
        return try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try requireWorker(node: node, on: connection)
                var anchor: Int64 = 0
                var gap = false
                if let requested {
                    if let row = try connection.query(
                        "SELECT \(columns) FROM event_ledger WHERE id = ? LIMIT 1", bindings: [.text(requested.eventID)]
                    ).first {
                        let record = try workerStreamRecord(row)
                        guard record.cursor == requested.token else { throw ClusterRemoteEventError.eventDigestMismatch }
                        _ = try ClusterRemoteEvent(record).verifiedRecord(node: node)
                        guard let position = Int64(exactly: record.position) else { throw ClusterRemoteEventError.invalidEvent }
                        anchor = position
                    } else {
                        gap = true
                    }
                }
                let rows = try connection.query("""
                    SELECT \(columns) FROM event_ledger
                    WHERE rowid > ? AND source = ? AND type IN (\(placeholders))
                        AND CASE WHEN json_valid(payload_json_redacted)
                            THEN COALESCE(lower(json_extract(payload_json_redacted, '$.nodeUUID')) = ?, 1)
                            ELSE 1 END
                    ORDER BY rowid ASC LIMIT ?
                    """, bindings: [.int64(anchor), .text(ClusterEventPayload.source)] + kinds.map(SQLiteValue.text)
                        + [nodeKey, .int(pageSize + 1)])
                let events = try rows.prefix(pageSize).map { try ClusterRemoteEvent(workerStreamRecord($0)) }
                let page = Self(
                    nodeUUID: node, requestedCursor: cursor, nextCursor: events.last?.cursor ?? (gap ? nil : cursor),
                    retentionGap: gap, moreAvailable: rows.count > pageSize, events: events
                )
                _ = try page.verifiedRecords(node: node)
                return page
            }
        }
    }

    private static func workerStreamRecord(_ row: [String?]) throws -> HostwrightEventStreamRecord {
        do {
            return try streamRecord(row)
        } catch StateStoreError.invalidRecord, HostwrightEventStreamError.invalidCursor {
            throw ClusterRemoteEventError.invalidEvent
        }
    }

    static func requireWorker(node: UUID, on connection: SQLiteConnection) throws {
        guard try connection.query("""
            SELECT 1 FROM cluster_membership WHERE singleton = 1 AND node_uuid = ?
              AND NOT EXISTS (SELECT 1 FROM cluster_identity WHERE singleton = 1)
              AND NOT EXISTS (SELECT 1 FROM cluster_worker_reset WHERE completed = 0)
            """, bindings: [.text(node.uuidString.lowercased())]) == [["1"]] else { throw ClusterRemoteEventError.unauthorizedNode }
    }

    func verifiedRecords(node: UUID) throws -> [EventRecord] {
        guard nodeUUID == node, events.count <= Self.maximumEvents, !retentionGap || requestedCursor != nil,
              !moreAvailable || !events.isEmpty,
              nextCursor == (events.last?.cursor ?? (retentionGap ? nil : requestedCursor)),
              !events.contains(where: { $0.cursor == requestedCursor }) else {
            throw ClusterRemoteEventError.invalidPage
        }
        let requested = try requestedCursor.map(HostwrightEventCursor.init(token:))
        let records = try events.map { try $0.verifiedRecord(node: node) }
        guard Set(records.map(\.id)).count == records.count else { throw ClusterRemoteEventError.invalidPage }
        if let requested, records.contains(where: { $0.id == requested.eventID }) {
            throw ClusterRemoteEventError.eventConflict
        }
        return records
    }
}

package struct ClusterRemoteEvent: Codable, Equatable, Sendable {
    package let cursor: String
    package let timestamp: String
    package let severity: String
    package let type: String
    package let projectID: String?
    package let payloadJSONRedacted: String

    static let workerKinds: Set<ClusterEventKind> = [
        .nodeJoined, .nodeRejoined, .nodeCertificateRotated,
        .linkConnected, .linkHeartbeat, .linkDisconnected, .linkRestoreInventory,
        .assignmentAccepted, .assignmentCompleted, .assignmentRefused, .assignmentReplicaReplaced,
        .imagePrepared, .tunnelOpened, .tunnelClosed, .serviceStreamDenied, .secretRevoked,
    ]

    init(_ record: HostwrightEventStreamRecord) throws {
        let event = record.event
        guard event.source == ClusterEventPayload.source, event.message == event.type,
              event.serviceName == nil, event.runtimeAdapter == nil else { throw ClusterRemoteEventError.invalidEvent }
        cursor = record.cursor
        timestamp = event.timestamp
        severity = event.severity.rawValue
        type = event.type
        projectID = event.projectID
        payloadJSONRedacted = event.payloadJSONRedacted
    }

    func verifiedRecord(node: UUID) throws -> EventRecord {
        let anchor = try HostwrightEventCursor(token: cursor)
        guard let eventID = UUID(uuidString: anchor.eventID), eventID.uuidString.lowercased() == anchor.eventID,
              let severity = StateEventSeverity(rawValue: severity),
              let kind = ClusterEventKind(rawValue: type), Self.workerKinds.contains(kind),
              timestamp.utf8.count <= 32, ISO8601DateFormatter().date(from: timestamp) != nil,
              projectID.map({ $0.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._:-]{0,254}/) != nil }) ?? true,
              let payload = ClusterEventPayload.decode(payloadJSONRedacted), payload.nodeUUID == node,
              (payload.name != nil) == (kind == .secretRevoked) else {
            throw ClusterRemoteEventError.invalidEvent
        }
        let validated = try EventLedger.clusterRecord(
            kind, operation: ClusterOperationContext(clusterOperationUUID: payload.clusterOperationUUID), nodeUUID: node,
            projectID: projectID, severity: severity, link: payload.link,
            assignmentLatencyMilliseconds: payload.assignmentLatencyMilliseconds, name: payload.name, nodeCondition: payload.nodeCondition,
            assignmentRefusal: payload.assignmentRefusal, rolloutPermitUUID: payload.rolloutPermitUUID
        ).redacted()
        guard validated.payloadJSONRedacted == payloadJSONRedacted else { throw ClusterRemoteEventError.invalidEvent }
        let record = EventRecord(
            id: anchor.eventID, timestamp: timestamp, severity: severity, type: type, source: validated.source,
            projectID: projectID, serviceName: nil, runtimeAdapter: nil, message: validated.message,
            payloadJSONRedacted: validated.payloadJSONRedacted
        )
        guard try HostwrightEventStreamRecord(position: 1, event: record).cursor == cursor else {
            throw ClusterRemoteEventError.eventDigestMismatch
        }
        return record
    }
}
