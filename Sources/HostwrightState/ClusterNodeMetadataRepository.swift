import Foundation
import HostwrightControlPlane
import HostwrightObservability
import HostwrightScheduler

package enum ClusterNodeMetadataChange: Equatable, Sendable {
    case label(key: String, value: String?)
    case setTaint(NodeTaint)
    case removeTaint(key: String, effect: TaintEffect)
}

package enum ClusterNodeMetadataError: Error, StateTransactionPreservedError {
    case reservedKey, targetUnavailable, metadataTooLarge, drainInProgress
}

struct ClusterNodeMetadata: Equatable, Encodable {
    private static let maximumEncodedBytes = 65_536

    var labels: [String: String]
    var taints: [NodeTaint]

    init(labels: [String: String], taints: [NodeTaint]) {
        self.labels = labels
        self.taints = taints
    }

    init(labelsJSON: String, taintsJSON: String) throws {
        let decoder = JSONDecoder()
        let labels = try decoder.decode([String: String].self, from: Data(labelsJSON.utf8))
        self.labels = try SchedulerCanonicalization.labels(labels, field: "node-label")
        self.taints = try decoder.decode([NodeTaint].self, from: Data(taintsJSON.utf8))
    }

    mutating func apply(_ change: ClusterNodeMetadataChange) throws {
        let key: String
        switch change {
        case .label(let label, _), .removeTaint(let label, _): key = label
        case .setTaint(let taint): key = taint.key
        }
        guard !key.lowercased().hasPrefix("hostwright.io/") else { throw ClusterNodeMetadataError.reservedKey }

        switch change {
        case .label(let key, let value):
            _ = try SchedulerCanonicalization.labels([key: value ?? ""], field: "node-label")
            labels[key] = value
            return
        case .setTaint(let taint):
            taints.removeAll { $0.key == taint.key && $0.effect == taint.effect }
            taints.append(taint)
        case .removeTaint(let key, let effect):
            _ = try NodeTaint(key: key, effect: effect)
            taints.removeAll { $0.key == key && $0.effect == effect }
        }
        taints.sort { ($0.key, $0.effect.rawValue) < ($1.key, $1.effect.rawValue) }
    }

    func encoded() throws -> (labels: String, taints: String) {
        let labels = try ControlPlaneCanonicalJSON.encode(labels)
        let taints = try ControlPlaneCanonicalJSON.encode(taints)
        guard labels.count + taints.count <= Self.maximumEncodedBytes else {
            throw ClusterNodeMetadataError.metadataTooLarge
        }
        return (String(decoding: labels, as: UTF8.self), String(decoding: taints, as: UTF8.self))
    }
}

package struct ClusterNodeMetadataRepository: Sendable {
    private let store: SQLiteStateStore

    package init(store: SQLiteStateStore) {
        self.store = store
    }

    static func requirePlacementMetadata(_ binding: SchedulerDecisionWorkloadBinding, on connection: SQLiteConnection) throws {
        guard let digest = binding.nodeMetadataDigest else { return }
        let row = try connection.query(
            """
            SELECT labels_json, taints_json FROM cluster_nodes
            WHERE node_uuid = ? AND revoked_at_ms IS NULL AND requires_reauthorization = 0 AND cordoned = 0
            """,
            bindings: [.text(binding.nodeID.uuidString.lowercased())]
        ).first
        guard let labels = row?[0], let taints = row?[1],
              try SchedulerAdmissionCanonicalJSON.digest(ClusterNodeMetadata(labelsJSON: labels, taintsJSON: taints)) == digest else {
            throw SchedulerAdmissionError.staleInput(field: "node-placement-metadata")
        }
    }

    package func target(nameOrUUID identifier: String) throws -> UUID? {
        let node = UUID(uuidString: identifier)?.uuidString.lowercased()
        let uuid = node.map(SQLiteValue.text) ?? .null
        return try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                let row = try connection.query("""
                    WITH control AS (\(ClusterNodeRepository.localControlIdentityQuery))
                    SELECT CASE WHEN target.revoked_at_ms IS NULL AND target.requires_reauthorization = 0
                        AND (target.role = 'worker' OR target.node_uuid = control.node_uuid)
                        AND target.certificate_generation = control.certificate_generation
                        THEN target.node_uuid END
                    FROM cluster_nodes AS target CROSS JOIN control
                    WHERE target.node_uuid = ? OR target.name = ? ORDER BY target.node_uuid = ? DESC LIMIT 1
                    """, bindings: [uuid, .text(identifier), uuid]).first
                return row?[0].flatMap(UUID.init(uuidString:))
            }
        }
    }

    package func setCordoned(_ cordoned: Bool, to nodeUUID: UUID) throws {
        try store.withValidatedConnection { connection in
            try connection.transaction {
                let node = SQLiteValue.text(nodeUUID.uuidString.lowercased())
                guard let previous = try connection.query("""
                    WITH control AS (\(ClusterNodeRepository.localControlIdentityQuery))
                    SELECT target.cordoned FROM cluster_nodes AS target CROSS JOIN control
                    WHERE target.node_uuid = ? AND target.revoked_at_ms IS NULL AND target.requires_reauthorization = 0
                        AND (target.role = 'worker' OR target.node_uuid = control.node_uuid)
                        AND target.certificate_generation = control.certificate_generation
                    """, bindings: [node]).first?[0], ["0", "1"].contains(previous) else {
                    throw ClusterNodeMetadataError.targetUnavailable
                }
                guard (previous == "1") != cordoned else { return }
                if !cordoned, try ClusterInitialUpJournal.hasUnfinishedDrain(source: nodeUUID, on: connection) {
                    throw ClusterNodeMetadataError.drainInProgress
                }
                try connection.run("UPDATE cluster_nodes SET cordoned = ? WHERE node_uuid = ?",
                                   bindings: [.int(cordoned ? 1 : 0), node])
                let event = try EventLedger.clusterRecord(
                    cordoned ? .nodeCordoned : .nodeUncordoned, operation: ClusterOperationContext(), nodeUUID: nodeUUID
                )
                try EventLedger.insert(event.redacted(), on: connection)
            }
        }
    }

    package func apply(_ change: ClusterNodeMetadataChange, to nodeUUID: UUID) throws {
        try store.withValidatedConnection { connection in
            try connection.transaction {
                let node = SQLiteValue.text(nodeUUID.uuidString.lowercased())
                guard let row = try connection.query("""
                    WITH control AS (\(ClusterNodeRepository.localControlIdentityQuery))
                    SELECT target.labels_json, target.taints_json FROM cluster_nodes AS target CROSS JOIN control
                    WHERE target.node_uuid = ? AND target.revoked_at_ms IS NULL AND target.requires_reauthorization = 0
                        AND (target.role = 'worker' OR target.node_uuid = control.node_uuid)
                        AND target.certificate_generation = control.certificate_generation
                    """, bindings: [node]).first,
                    let labels = row[0], let taints = row[1] else {
                    throw ClusterNodeMetadataError.targetUnavailable
                }
                let previous = try ClusterNodeMetadata(labelsJSON: labels, taintsJSON: taints)
                var updated = previous
                try updated.apply(change)
                guard updated != previous else { return }
                let encoded = try updated.encoded()
                try connection.run("""
                    UPDATE cluster_nodes SET labels_json = ?, taints_json = ? WHERE node_uuid = ?
                    """, bindings: [.text(encoded.labels), .text(encoded.taints), node])
                let event = try EventLedger.clusterRecord(.nodeMetadataChanged, operation: ClusterOperationContext(), nodeUUID: nodeUUID)
                try EventLedger.insert(event.redacted(), on: connection)
            }
        }
    }
}
