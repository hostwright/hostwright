import Foundation

extension ClusterInitialUpJournal {
    package struct ReplacementLoss: Codable, Equatable, Sendable {
        package let source: UUID
        package let sourceServerSHA256: String
        package let predecessor: ClusterAssignmentBinding
        package let previousOperation: UUID
        package let heartbeatAtMilliseconds: Int64
    }

    package func replacementLoss(
        _ previous: Entry, source: UUID, authority: ClusterWorkerRemovalAuthority, now: Date = Date()
    ) throws -> ReplacementLoss? {
        guard let timestamp = ClusterNodeRepository.milliseconds(now) else { throw ClusterAssignmentStateError.invalidBinding }
        return try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try Self.replacementLoss(previous, source: source, authority: authority, timestamp: timestamp, on: connection)
            }
        }
    }

    package func nextAssignmentGeneration(
        project: UUID, node: UUID, authority: ClusterWorkerRemovalAuthority
    ) throws -> Int64 {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try Self.requireAuthority(authority, on: connection)
                return try Self.nextAssignmentGeneration(project: project, node: node, on: connection)
            }
        }
    }

    static func nextAssignmentGeneration(project: UUID, node: UUID, on connection: SQLiteConnection) throws -> Int64 {
        let latest = try latestAssignmentGeneration(project: project, node: node, on: connection)
        guard latest < Int64.max else { throw ClusterAssignmentStateError.invalidBinding }
        return latest + 1
    }

    static func latestAssignmentGeneration(project: UUID, node: UUID, on connection: SQLiteConnection) throws -> Int64 {
        let pair = [key(project), key(node)]
        let rows = try connection.query("""
            SELECT COALESCE(MAX(generation), 0) FROM (
                SELECT generation FROM cluster_assignments WHERE project_uuid = ? AND node_uuid = ?
                UNION ALL SELECT generation FROM cluster_recovery_generation_floors WHERE project_uuid = ? AND node_uuid = ?
                UNION ALL SELECT generation FROM cluster_superseded_stops WHERE project_uuid = ? AND source_node_uuid = ?
            )
            """, bindings: pair + pair + pair)
        guard let latest = (rows.first?.first ?? nil).flatMap(Int64.init) else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        return latest
    }

    static func replacementLoss(
        _ previous: Entry, source: UUID, authority: ClusterWorkerRemovalAuthority, timestamp: Int64, on connection: SQLiteConnection
    ) throws -> ReplacementLoss? {
        guard try ClusterAutoReplacementPolicy.enabled(authority: authority, on: connection),
              previous.options.matches(authority), let predecessor = previous.assignments[source],
              predecessor.generation < Int64.max, previous.outcomes.values.allSatisfy({ $0.status == .executed }),
              try load(project: previous.projectUUID, on: connection) == previous,
              try !hasTeardown(project: previous.projectUUID, on: connection),
              try !hasUnsettledDisruptions(project: previous.projectUUID, on: connection) else { return nil }
        // Unknown alone also covers nodes with missing heartbeats or invalid membership.
        let rows = try connection.query(ClusterHeartbeatRepository.conditionQuery + "\n" + """
            SELECT server_certificate_sha256, receipt_ms FROM roster
            WHERE node_uuid = ? AND role = 'worker' AND current_condition = 'Unknown'
                AND revoked_at_ms IS NULL AND requires_reauthorization = 0
                AND current_generation = 1 AND leaf_expires_at_ms > now_ms
                AND json_extract(capacity_report_json, '$.productVersion') = product_version
                AND receipt_ms IS NOT NULL AND now_ms - receipt_ms >= heartbeat_unknown_ms
            """, bindings: ClusterHeartbeatRepository.conditionBindings(now: timestamp) + [key(source)])
        guard let row = rows.first, let leaf = row[0], let heartbeat = row[1].flatMap(Int64.init) else { return nil }
        try ClusterWorkerRemovalRepository.requireActiveWorker(source, authority: authority, presentedLeaf: .server(leaf),
                                                             nowMilliseconds: timestamp, on: connection)
        return ReplacementLoss(source: source, sourceServerSHA256: leaf, predecessor: predecessor,
                               previousOperation: previous.operationUUID, heartbeatAtMilliseconds: heartbeat)
    }
}
