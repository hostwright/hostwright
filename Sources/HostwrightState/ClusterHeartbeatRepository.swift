import Foundation
import HostwrightCore

public struct ClusterHeartbeatPolicy: Equatable, Sendable {
    public static let standard = Self(notReadyMilliseconds: 30_000, unknownMilliseconds: 120_000)

    public let notReadyMilliseconds: Int64
    public let unknownMilliseconds: Int64

    public init(notReadySeconds: Int, unknownSeconds: Int) throws {
        guard (5...86_400).contains(unknownSeconds), (5..<unknownSeconds).contains(notReadySeconds) else {
            throw ClusterHeartbeatError.invalidThresholds
        }
        self.init(notReadyMilliseconds: Int64(notReadySeconds) * 1_000, unknownMilliseconds: Int64(unknownSeconds) * 1_000)
    }

    private init(notReadyMilliseconds: Int64, unknownMilliseconds: Int64) {
        self.notReadyMilliseconds = notReadyMilliseconds
        self.unknownMilliseconds = unknownMilliseconds
    }
}

enum ClusterHeartbeatError: Error, StateTransactionPreservedError {
    case invalidThresholds, invalidClock, invalidNode
}

package struct ClusterHeartbeatRepository: Sendable {
    enum Condition: String {
        case ready = "Ready"
        case notReady = "NotReady"
        case unknown = "Unknown"
        case versionSkew = "VersionSkew"
    }

    static let conditionQuery = """
        WITH clock(now_ms, product_version) AS (VALUES (?, ?)),
        evidence AS (
            SELECT n.*, c.recovery_hold, clock.now_ms, c.heartbeat_not_ready_ms, c.heartbeat_unknown_ms, clock.product_version,
                n.certificate_generation = c.certificate_generation AS current_generation,
                CASE
                    WHEN n.role = 'control' AND n.certificate_generation = c.certificate_generation
                        AND n.capacity_report_json IS NOT NULL THEN n.capacity_received_at_ms
                    WHEN n.role = 'worker' AND n.certificate_generation = c.certificate_generation
                        AND n.leaf_expires_at_ms > clock.now_ms THEN n.last_heartbeat_at_ms
                END AS receipt_ms
            FROM cluster_nodes n
            JOIN cluster_identity c ON c.singleton = 1 AND c.certificate_generation IS NOT NULL
            CROSS JOIN clock
            WHERE n.role = 'worker' OR n.node_uuid = c.control_node_uuid
        ),
        roster AS (
            SELECT evidence.*,
                CASE
                    WHEN revoked_at_ms IS NOT NULL THEN 'Revoked'
                    WHEN recovery_hold != 0 OR requires_reauthorization != 0 THEN 'Unknown'
                    WHEN condition = 'VersionSkew' OR (
                        role = 'worker' AND capacity_report_json IS NOT NULL
                        AND json_extract(capacity_report_json, '$.productVersion') IS NOT product_version
                    ) THEN 'VersionSkew'
                    WHEN receipt_ms IS NULL
                        OR receipt_ms > now_ms OR now_ms - receipt_ms >= heartbeat_unknown_ms THEN 'Unknown'
                    WHEN now_ms - receipt_ms >= heartbeat_not_ready_ms THEN 'NotReady'
                    ELSE 'Ready'
                END AS current_condition
            FROM evidence
        )
        """

    static func conditionBindings(now: Int64) -> [SQLiteValue] {
        [.int64(now), .text(HostwrightIdentity.version)]
    }

    private let store: SQLiteStateStore

    package init(store: SQLiteStateStore) {
        self.store = store
    }

    package func refreshConditions(policy: ClusterHeartbeatPolicy? = nil, now: Date = Date()) throws {
        guard let current = ClusterNodeRepository.milliseconds(now) else { throw ClusterHeartbeatError.invalidClock }
        try store.withValidatedConnection { connection in
            try connection.transaction {
                guard try ClusterNodeRepository.localControlIdentity(connection) != nil else { return }
                if let policy {
                    let thresholds: [SQLiteValue] = [.int64(policy.notReadyMilliseconds), .int64(policy.unknownMilliseconds)]
                    try connection.run("""
                        UPDATE cluster_identity SET heartbeat_not_ready_ms = ?, heartbeat_unknown_ms = ?
                        WHERE singleton = 1 AND (heartbeat_not_ready_ms != ? OR heartbeat_unknown_ms != ?)
                        """, bindings: thresholds + thresholds)
                }
                let rows = try connection.query(
                    Self.conditionQuery + "\n" + """
                        SELECT node_uuid, condition, current_condition FROM roster
                        WHERE condition != current_condition AND revoked_at_ms IS NULL
                        ORDER BY receipt_ms, node_uuid LIMIT ?
                        """,
                    bindings: Self.conditionBindings(now: current) + [.int(ClusterNodeRepository.pageSize)]
                )
                for row in rows {
                    guard let nodeID = row[0], UUID(uuidString: nodeID) != nil, let previous = row[1],
                          let condition = row[2].flatMap(Condition.init(rawValue:)) else {
                        throw ClusterHeartbeatError.invalidNode
                    }
                    try Self.transition(nodeID: nodeID, from: previous, to: condition, now: now, on: connection)
                }
            }
        }
    }

    static func transition(
        nodeID: String, from previous: String, to condition: Condition, now: Date,
        clusterOperationUUID: UUID = UUID(), on connection: SQLiteConnection
    ) throws {
        guard previous != condition.rawValue else { return }
        try connection.run("UPDATE cluster_nodes SET condition = ? WHERE node_uuid = ?",
                           bindings: [.text(condition.rawValue), .text(nodeID)])
        let eventType = "cluster.node.condition-changed"
        let event = EventRecord(
            id: UUID().uuidString.lowercased(), timestamp: ISO8601DateFormatter().string(from: now),
            severity: condition == .ready ? .info : .warning, type: eventType, source: "cluster",
            projectID: nil, serviceName: nil, runtimeAdapter: nil, message: eventType,
            payloadJSONRedacted: try StateJSON.encode([
                "clusterOperationUUID": clusterOperationUUID.uuidString.lowercased(),
                "nodeUUID": nodeID,
                "nodeCondition": condition.rawValue
            ])
        )
        try EventLedger.insert(event.redacted(), on: connection)
    }
}
