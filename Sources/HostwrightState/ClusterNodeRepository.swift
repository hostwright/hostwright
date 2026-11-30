import Foundation
import HostwrightControlPlane

package struct ClusterNodeCapacityReport: Codable, Equatable, Sendable {
    package let capacity: SchedulerNodeCapacitySnapshot
    package let pressure: SchedulerHostPressureRecord

    package init(capacity: SchedulerNodeCapacitySnapshot, pressure: SchedulerHostPressureRecord) throws {
        guard capacity.nodeID == pressure.nodeID, capacity.capacity.resourceNames == ["cpu", "memory"] else {
            throw ClusterNodeReportError.invalidReport
        }
        self.capacity = capacity
        self.pressure = pressure
    }

    package init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            capacity: fields.decode(SchedulerNodeCapacitySnapshot.self, forKey: .capacity),
            pressure: fields.decode(SchedulerHostPressureRecord.self, forKey: .pressure)
        )
    }
}

package struct ClusterNodeStatusRecord: Encodable, Sendable {
    package enum Role: String, Encodable, Sendable { case control, worker }
    package enum CapacityStatus: String, Encodable, Sendable { case current, stale, unavailable }

    package let nodeUUID: UUID
    package let name: String
    package let role: Role
    package let condition: String
    package let cordoned: Bool
    package let lastHeartbeatAtMilliseconds: Int64?
    package let capacityReceivedAtMilliseconds: Int64?
    package let capacityStatus: CapacityStatus
    package let capacity: ClusterNodeCapacityReport?
}

enum ClusterNodeReportError: Error, StateTransactionPreservedError {
    case invalidReport, staleReport, unauthorizedNode
}

package struct ClusterNodeRepository: Sendable {
    package struct ControlIdentity: Equatable, Sendable {
        package let nodeUUID: UUID
        package let certificateGeneration: Int64
    }

    package struct Page: Sendable {
        package let nodes: [ClusterNodeStatusRecord]
        package let nextName: String?
    }

    package static let pageSize = 64
    private static let maximumReportBytes = 65_536
    private static let maximumAgeMilliseconds: Int64 = 30_000
    private let store: SQLiteStateStore
    private static let roster = ClusterHeartbeatRepository.conditionQuery + "\n" + """
        SELECT node_uuid, name, role, current_condition, cordoned, last_heartbeat_at_ms,
               capacity_received_at_ms, capacity_sha256, capacity_report_json, recovery_hold,
               revoked_at_ms, requires_reauthorization, leaf_expires_at_ms
        FROM roster
        """

    package init(store: SQLiteStateStore) {
        self.store = store
    }

    package func list(after name: String?, now: Date = Date()) throws -> Page {
        guard let current = Self.milliseconds(now) else { throw ClusterHeartbeatError.invalidClock }
        return try store.withValidatedConnection(readOnly: true) { connection in
            let rows = try connection.query(
                Self.roster + " WHERE (? IS NULL OR name > ?) ORDER BY name LIMIT ?",
                bindings: [.int64(current), optionalText(name), optionalText(name), .int(Self.pageSize + 1)]
            )
            let nodes = try rows.prefix(Self.pageSize).map { try Self.status($0, now: current) }
            return Page(nodes: nodes, nextName: rows.count > Self.pageSize ? nodes.last?.name : nil)
        }
    }

    package func load(nameOrUUID identifier: String, now: Date = Date()) throws -> ClusterNodeStatusRecord? {
        guard let current = Self.milliseconds(now) else { throw ClusterHeartbeatError.invalidClock }
        let id = UUID(uuidString: identifier)?.uuidString.lowercased()
        return try store.withValidatedConnection(readOnly: true) { connection in
            try connection.query(
                Self.roster + " WHERE node_uuid = ? OR name = ? ORDER BY node_uuid = ? DESC LIMIT 1",
                bindings: [.int64(current), optionalText(id), .text(identifier), optionalText(id)]
            ).first.map { try Self.status($0, now: current) }
        }
    }

    package func localControlIdentity() throws -> ControlIdentity? {
        try store.withValidatedConnection(readOnly: true, Self.localControlIdentity)
    }

    static func localControlIdentity(_ connection: SQLiteConnection) throws -> ControlIdentity? {
        let row = try connection.query("""
            SELECT n.node_uuid, n.certificate_generation
            FROM cluster_identity c JOIN cluster_nodes n ON n.node_uuid = c.control_node_uuid
            WHERE c.singleton = 1 AND c.recovery_hold = 0 AND c.certificate_generation = n.certificate_generation
              AND n.role = 'control' AND n.revoked_at_ms IS NULL
            """).first
        guard let row else { return nil }
        guard let id = row[0].flatMap(UUID.init(uuidString:)), let generation = row[1].flatMap(Int64.init) else {
            throw ClusterNodeReportError.invalidReport
        }
        return ControlIdentity(nodeUUID: id, certificateGeneration: generation)
    }

    package func recordLocalControlReport(
        _ report: ClusterNodeCapacityReport, identity: ControlIdentity, now: Date
    ) throws {
        guard let receivedAt = Self.milliseconds(now), report.capacity.nodeID == identity.nodeUUID,
              Self.isCurrent(report, receivedAt: receivedAt, now: receivedAt) else {
            throw ClusterNodeReportError.staleReport
        }
        let json = try ControlPlaneCanonicalJSON.encode(report)
        guard json.count <= Self.maximumReportBytes else { throw ClusterNodeReportError.invalidReport }
        try store.withValidatedConnection { connection in
            try connection.transaction {
                guard try Self.localControlIdentity(connection) == identity else {
                    throw ClusterNodeReportError.unauthorizedNode
                }
                let nodeID = identity.nodeUUID.uuidString.lowercased()
                guard let row = try connection.query("""
                    SELECT capacity_sha256, capacity_report_json, capacity_received_at_ms, condition
                    FROM cluster_nodes WHERE node_uuid = ?
                    """, bindings: [.text(nodeID)]).first, let previousCondition = row[3] else {
                    throw ClusterNodeReportError.invalidReport
                }
                if let prior = try Self.report(for: identity.nodeUUID, digest: row[0], json: row[1]) {
                    if prior == report { return }
                    guard let previousReceipt = row[2].flatMap(Int64.init), receivedAt >= previousReceipt,
                          report.pressure.generation > prior.pressure.generation,
                          report.capacity.generation > prior.capacity.generation || report.capacity == prior.capacity else {
                        throw ClusterNodeReportError.staleReport
                    }
                }
                try connection.run("""
                    UPDATE cluster_nodes
                    SET capacity_sha256 = ?, capacity_report_json = ?, capacity_received_at_ms = ?
                    WHERE node_uuid = ?
                    """, bindings: [
                        .text(report.capacity.capacityDigest), .text(String(decoding: json, as: UTF8.self)),
                        .int64(receivedAt), .text(nodeID)
                    ])
                try ClusterHeartbeatRepository.transition(
                    nodeID: nodeID, from: previousCondition, to: .ready, now: now, on: connection
                )
            }
        }
    }

    private static func status(_ row: [String?], now current: Int64) throws -> ClusterNodeStatusRecord {
        guard row.count == 13, let id = row[0].flatMap(UUID.init(uuidString:)), let name = row[1],
              let role = row[2].flatMap(ClusterNodeStatusRecord.Role.init), let condition = row[3] else {
            throw ClusterNodeReportError.invalidReport
        }
        let capacity = try report(for: id, digest: row[7], json: row[8])
        let receivedAt = row[6].flatMap(Int64.init)
        let capacityStatus: ClusterNodeStatusRecord.CapacityStatus
        if let capacity, let receivedAt {
            let validIdentity = row[9] == "0" && row[10] == nil && row[11] == "0"
                && (role == .control || row[12].flatMap(Int64.init).map { $0 > current } == true)
            capacityStatus = validIdentity && isCurrent(capacity, receivedAt: receivedAt, now: current) ? .current : .stale
        } else {
            guard capacity == nil, receivedAt == nil else { throw ClusterNodeReportError.invalidReport }
            capacityStatus = .unavailable
        }
        return ClusterNodeStatusRecord(
            nodeUUID: id, name: name, role: role, condition: condition, cordoned: row[4] == "1",
            lastHeartbeatAtMilliseconds: row[5].flatMap(Int64.init), capacityReceivedAtMilliseconds: receivedAt,
            capacityStatus: capacityStatus, capacity: capacity
        )
    }

    private static func report(for nodeUUID: UUID, digest: String?, json: String?) throws -> ClusterNodeCapacityReport? {
        guard let json else { return nil }
        guard json.utf8.count <= maximumReportBytes, let report = try? JSONDecoder().decode(
            ClusterNodeCapacityReport.self, from: Data(json.utf8)
        ), report.capacity.nodeID == nodeUUID, report.capacity.capacityDigest == digest else {
            throw ClusterNodeReportError.invalidReport
        }
        return report
    }

    private static func isCurrent(
        _ report: ClusterNodeCapacityReport, receivedAt: Int64, now: Int64
    ) -> Bool {
        guard let observation = try? SchedulerAdmissionValidation.timestamp(
            report.pressure.observedAt, field: "cluster-pressure-observed-at"
        ), let observedAt = milliseconds(observation) else { return false }
        return receivedAt <= now && now - receivedAt < maximumAgeMilliseconds
            && observedAt <= now && now - observedAt < maximumAgeMilliseconds
    }

    static func milliseconds(_ date: Date) -> Int64? {
        guard let value = Int64(exactly: (date.timeIntervalSince1970 * 1_000).rounded(.down)), value >= 0 else { return nil }
        return value
    }
}
