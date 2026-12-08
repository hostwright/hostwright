import CryptoKit
import Foundation
import HostwrightControlPlane

package struct ClusterWorkerRemovalAuthority: Equatable, Sendable {
    package let clusterUUID: UUID
    package let controlNodeUUID: UUID
    package let membershipEpoch: Int64
    package let authorityGeneration: Int64
    package let authoritySHA256: String

    func sameIdentity(as other: Self) -> Bool {
        clusterUUID == other.clusterUUID && controlNodeUUID == other.controlNodeUUID
            && authorityGeneration == other.authorityGeneration && authoritySHA256 == other.authoritySHA256
    }
}

package struct ClusterWorkerRemovalIntent: Codable, Equatable, Sendable {
    package struct LeafPair: Codable, Equatable, Sendable {
        package let serverSHA256: String
        package let clientSHA256: String

        var isValid: Bool {
            serverSHA256 != clientSHA256 && serverSHA256.wholeMatch(of: /[0-9a-f]{64}/) != nil
                && clientSHA256.wholeMatch(of: /[0-9a-f]{64}/) != nil
        }
    }

    package struct Rotation: Codable, Equatable, Sendable {
        package let id: UUID
        package let leaves: LeafPair
    }

    package let id: UUID
    package let clusterUUID: UUID
    package let controlNodeUUID: UUID
    package let workerUUID: UUID
    package let authorityGeneration: Int64
    package let authoritySHA256: String
    package let previousEpoch: Int64
    package let revokedEpoch: Int64
    package let revokedAtMilliseconds: Int64
    package let activeLeaves: LeafPair?
    package let rotation: Rotation?

    package func proofSHA256() throws -> String {
        SHA256.hash(data: try ControlPlaneCanonicalJSON.encode(self)).map { String(format: "%02x", $0) }.joined()
    }

    private var isValid: Bool {
        controlNodeUUID != workerUUID && authorityGeneration > 0
            && authoritySHA256.wholeMatch(of: /[0-9a-f]{64}/) != nil
            && previousEpoch > 0 && previousEpoch < Int64.max && revokedEpoch == previousEpoch + 1
            && revokedAtMilliseconds >= 0 && (activeLeaves?.isValid ?? true)
            && (rotation == nil || (activeLeaves != nil && rotation?.leaves.isValid == true))
    }

    package func validate() throws {
        guard isValid else { throw ClusterWorkerRemovalError.invalidRecord }
    }
}

package enum ClusterWorkerRemovalError: Error, Equatable, Sendable, StateTransactionPreservedError {
    case controlUnavailable, staleAuthority, workerNotFound, workerDenied, operationConflict, invalidRecord, invalidClock
}

package struct ClusterWorkerRemovalRepository: Sendable {
    package enum PresentedLeaf: Equatable, Sendable {
        case server(String)
        case client(String)
    }

    private let store: SQLiteStateStore

    package init(store: SQLiteStateStore) {
        self.store = store
    }

    package func controlAuthority() throws -> ClusterWorkerRemovalAuthority? {
        try store.withValidatedConnection(readOnly: true, Self.controlAuthority)
    }

    package func workerUUID(nameOrUUID identifier: String) throws -> UUID? {
        try store.withValidatedConnection(readOnly: true) { connection in
            if let uuid = UUID(uuidString: identifier) {
                return try connection.query(
                    "SELECT node_uuid FROM cluster_nodes WHERE role = 'worker' AND node_uuid = ?",
                    bindings: [.text(uuid.uuidString.lowercased())]
                ).first?[0].flatMap(UUID.init(uuidString:))
            }
            return try connection.query(
                "SELECT node_uuid FROM cluster_nodes WHERE role = 'worker' AND name = ?",
                bindings: [.text(identifier)]
            ).first?[0].flatMap(UUID.init(uuidString:))
        }
    }

    package func removal(for nodeUUID: UUID) throws -> ClusterWorkerRemovalIntent? {
        try store.withValidatedConnection(readOnly: true) { try Self.removal(for: nodeUUID, on: $0) }
    }

    package func undeliveredRemovals(after cursor: UUID?, limit: Int, now: Date = Date()) throws -> [ClusterWorkerRemovalIntent] {
        guard (1...32).contains(limit) else { throw ClusterWorkerRemovalError.invalidRecord }
        let stamp = try Self.milliseconds(now)
        return try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                guard let authority = try Self.controlAuthority(connection) else { return [] }
                return try connection.query("""
                    SELECT n.node_uuid FROM cluster_control_worker_removals r
                    JOIN cluster_nodes n USING (node_uuid)
                    WHERE n.node_uuid > ? AND n.role = 'worker' AND n.revoked_at_ms IS NOT NULL AND n.address IS NOT NULL
                        AND json_type(r.intent_json, '$.activeLeaves') = 'object'
                        AND json_extract(r.intent_json, '$.authorityGeneration') = ?
                        AND json_extract(r.intent_json, '$.authoritySHA256') = ?
                        AND (n.leaf_expires_at_ms > ? OR EXISTS (
                            SELECT 1 FROM operation_ledger rotation
                            WHERE rotation.id = 'cluster-control-removal-rotation:' || lower(json_extract(r.intent_json, '$.id'))
                                AND rotation.planned_action_type = 'cluster.control.removal-rotation'
                                AND json_extract(rotation.payload_json_redacted, '$.expiresAtMilliseconds') > ?
                        ))
                        AND (EXISTS (
                            SELECT 1 FROM operation_ledger pending
                            WHERE pending.id = 'cluster-control-removal-delivery:' || lower(json_extract(r.intent_json, '$.id'))
                                AND pending.planned_action_type = 'cluster.control.removal-delivery' AND pending.status = 'pending'
                        ) OR EXISTS (
                            SELECT 1 FROM operation_ledger runs
                            WHERE runs.id = 'cluster-control-run-removal:' || lower(json_extract(r.intent_json, '$.id'))
                                AND runs.planned_action_type = 'cluster.control.run-removal'
                        ))
                        AND NOT EXISTS (
                            SELECT 1 FROM operation_ledger l
                            WHERE l.id = 'cluster-control-removal-delivery:' || lower(json_extract(r.intent_json, '$.id'))
                                AND l.planned_action_type = 'cluster.control.removal-delivery' AND l.status = 'recorded'
                        )
                    ORDER BY n.node_uuid LIMIT ?
                    """, bindings: [.text(cursor?.uuidString.lowercased() ?? ""), .int64(authority.authorityGeneration),
                        .text(authority.authoritySHA256), .int64(stamp), .int64(stamp), .int(limit)]).map { row in
                    guard let node = row[0].flatMap(UUID.init(uuidString:)),
                          let intent = try Self.removal(for: node, on: connection) else { throw ClusterWorkerRemovalError.invalidRecord }
                    return intent
                }
            }
        }
    }

    package func deliveryRecorded(_ intent: ClusterWorkerRemovalIntent) throws -> Bool {
        try store.withValidatedConnection(readOnly: true) { try Self.deliveryRecorded(intent, on: $0) }
    }

    private static func deliveryRecorded(_ intent: ClusterWorkerRemovalIntent, on connection: SQLiteConnection) throws -> Bool {
        guard let row = try connection.query("""
            SELECT planned_action_type, plan_hash, idempotency_key, status FROM operation_ledger WHERE id = ?
            """, bindings: [.text(deliveryID(intent))]).first else { return false }
        guard row[0] == "cluster.control.removal-delivery", row[1] == (try intent.proofSHA256()),
              row[2] == intent.id.uuidString.lowercased(), row[3] == "recorded" || row[3] == "pending" else {
            throw ClusterWorkerRemovalError.invalidRecord
        }
        return row[3] == "recorded"
    }

    package func recordDelivery(_ intent: ClusterWorkerRemovalIntent, now: Date = Date()) throws {
        try store.withValidatedConnection { connection in
            try connection.transaction {
                guard try Self.removal(for: intent.workerUUID, on: connection) == intent,
                      let authority = try Self.controlAuthority(connection), authority.clusterUUID == intent.clusterUUID,
                      authority.controlNodeUUID == intent.controlNodeUUID, authority.authorityGeneration == intent.authorityGeneration,
                      authority.authoritySHA256 == intent.authoritySHA256 else { throw ClusterWorkerRemovalError.staleAuthority }
                if try Self.deliveryRecorded(intent, on: connection) { return }
                let stamp = ISO8601DateFormatter().string(from: now)
                try connection.run("""
                    INSERT INTO operation_ledger (id, created_at, updated_at, planned_action_type, status, idempotency_key, plan_hash, payload_json_redacted)
                    VALUES (?, ?, ?, 'cluster.control.removal-delivery', 'recorded', ?, ?, '{}')
                    ON CONFLICT(id) DO UPDATE SET status = 'recorded', updated_at = excluded.updated_at
                    """, bindings: [.text(Self.deliveryID(intent)), .text(stamp), .text(stamp),
                        .text(intent.id.uuidString.lowercased()), .text(try intent.proofSHA256())])
            }
        }
    }

    private static func deliveryID(_ intent: ClusterWorkerRemovalIntent) -> String {
        "cluster-control-removal-delivery:\(intent.id.uuidString.lowercased())"
    }

    package func requireActiveWorker(
        _ nodeUUID: UUID, authority: ClusterWorkerRemovalAuthority, presentedLeaf: PresentedLeaf, now: Date = Date()
    ) throws {
        let timestamp = try Self.milliseconds(now)
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try Self.requireActiveWorker(nodeUUID, authority: authority, presentedLeaf: presentedLeaf,
                                             nowMilliseconds: timestamp, on: connection)
            }
        }
    }

    static func requireActiveWorker(
        _ nodeUUID: UUID, authority: ClusterWorkerRemovalAuthority, presentedLeaf: PresentedLeaf,
        nowMilliseconds: Int64, on connection: SQLiteConnection
    ) throws {
        guard let current = try Self.controlAuthority(connection) else {
            throw ClusterWorkerRemovalError.controlUnavailable
        }
        guard current == authority else { throw ClusterWorkerRemovalError.staleAuthority }
        guard let node = try Self.loadNode(nodeUUID, on: connection), node.role == "worker",
              node.revokedAt == nil, !node.requiresReauthorization,
              node.generation == current.authorityGeneration, let expiresAt = node.expiresAt, expiresAt > nowMilliseconds,
              let leaves = node.leaves, leaves.isValid else {
            throw ClusterWorkerRemovalError.workerDenied
        }
        switch presentedLeaf {
        case .server(let fingerprint) where fingerprint == leaves.serverSHA256,
             .client(let fingerprint) where fingerprint == leaves.clientSHA256:
            return
        default:
            throw ClusterWorkerRemovalError.workerDenied
        }
    }

    package func revokeWorker(
        _ nodeUUID: UUID, authority: ClusterWorkerRemovalAuthority, operationUUID: UUID, now: Date = Date()
    ) throws -> ClusterWorkerRemovalIntent {
        let timestamp = try Self.milliseconds(now)
        return try store.withValidatedConnection { connection in
            try connection.transaction {
                guard let current = try Self.controlAuthority(connection) else {
                    throw ClusterWorkerRemovalError.controlUnavailable
                }
                guard current.sameIdentity(as: authority), authority.membershipEpoch <= current.membershipEpoch else {
                    throw ClusterWorkerRemovalError.staleAuthority
                }
                guard let node = try Self.loadNode(nodeUUID, on: connection), node.role == "worker" else {
                    throw ClusterWorkerRemovalError.workerNotFound
                }
                let key = nodeUUID.uuidString.lowercased()
                let operation = operationUUID.uuidString.lowercased()
                guard try connection.query("""
                    SELECT 1 FROM cluster_control_worker_removals
                    WHERE lower(json_extract(intent_json, '$.id')) = ? AND node_uuid != ? LIMIT 1
                    """, bindings: [.text(operation), .text(key)]).isEmpty else {
                    throw ClusterWorkerRemovalError.operationConflict
                }
                let prior = try Self.removal(for: nodeUUID, on: connection)
                if node.revokedAt != nil {
                    guard let prior else { throw ClusterWorkerRemovalError.invalidRecord }
                    return prior
                }
                guard prior == nil else { throw ClusterWorkerRemovalError.invalidRecord }
                guard current == authority, current.membershipEpoch < Int64.max else {
                    throw ClusterWorkerRemovalError.staleAuthority
                }

                let leaves = node.generation == current.authorityGeneration
                    && !node.requiresReauthorization && node.leaves?.isValid == true ? node.leaves : nil
                let rotation = try leaves.flatMap {
                    try Self.rotation(nodeUUID, generation: current.authorityGeneration,
                                      leaves: $0, now: timestamp, on: connection)
                }
                let intent = ClusterWorkerRemovalIntent(
                    id: operationUUID, clusterUUID: current.clusterUUID, controlNodeUUID: current.controlNodeUUID,
                    workerUUID: nodeUUID, authorityGeneration: current.authorityGeneration,
                    authoritySHA256: current.authoritySHA256, previousEpoch: current.membershipEpoch,
                    revokedEpoch: current.membershipEpoch + 1, revokedAtMilliseconds: timestamp,
                    activeLeaves: leaves, rotation: rotation?.scope
                )
                try intent.validate()
                try connection.run("""
                    UPDATE cluster_nodes SET revoked_at_ms = ?, condition = 'Revoked', cordoned = 1,
                        capacity_sha256 = NULL, capacity_report_json = NULL, capacity_received_at_ms = NULL,
                        last_heartbeat_at_ms = NULL
                    WHERE node_uuid = ?
                    """, bindings: [.int64(timestamp), .text(key)])
                try connection.run("UPDATE cluster_identity SET membership_epoch = ? WHERE singleton = 1",
                                   bindings: [.int64(intent.revokedEpoch)])
                let json = String(decoding: try ControlPlaneCanonicalJSON.encode(intent), as: UTF8.self)
                try connection.run("INSERT INTO cluster_control_worker_removals (node_uuid, intent_json) VALUES (?, ?)",
                                   bindings: [.text(key), .text(json)])
                try Self.clearAuthorityAndProjections(node: key, timestamp: timestamp, on: connection)
                if leaves != nil {
                    let stamp = ISO8601DateFormatter().string(from: now)
                    try connection.run("""
                        INSERT INTO operation_ledger (id, created_at, updated_at, planned_action_type, status, idempotency_key, plan_hash, payload_json_redacted)
                        VALUES (?, ?, ?, 'cluster.control.removal-delivery', 'pending', ?, ?, '{}')
                        """, bindings: [.text(Self.deliveryID(intent)), .text(stamp), .text(stamp), .text(operation), .text(try intent.proofSHA256())])
                }
                if let rotation {
                    let stamp = ISO8601DateFormatter().string(from: now)
                    try connection.run("""
                        INSERT INTO operation_ledger (id, created_at, updated_at, planned_action_type, status, idempotency_key, plan_hash, payload_json_redacted)
                        VALUES (?, ?, ?, 'cluster.control.removal-rotation', 'recorded', ?, ?, ?)
                        """, bindings: [.text("cluster-control-removal-rotation:\(operation)"), .text(stamp), .text(stamp),
                            .text(operation), .text(try intent.proofSHA256()), .text(try StateJSON.encode(["expiresAtMilliseconds": rotation.expiry]))])
                }
                let eventType = "cluster.node.removed"
                let event = EventRecord(
                    id: UUID().uuidString.lowercased(), timestamp: ISO8601DateFormatter().string(from: now),
                    severity: .info, type: eventType, source: "cluster", projectID: nil,
                    serviceName: nil, runtimeAdapter: nil, message: eventType,
                    payloadJSONRedacted: try StateJSON.encode(["clusterOperationUUID": operation, "nodeUUID": key])
                )
                try EventLedger.insert(event.redacted(), on: connection)
                return intent
            }
        }
    }

    static func controlAuthority(_ connection: SQLiteConnection) throws -> ClusterWorkerRemovalAuthority? {
        guard let row = try connection.query("""
            SELECT c.cluster_uuid, c.control_node_uuid, c.membership_epoch, c.certificate_generation, c.ca_certificate_sha256
            FROM cluster_identity c JOIN cluster_nodes n ON n.node_uuid = c.control_node_uuid
            WHERE c.singleton = 1 AND c.recovery_hold = 0
                AND n.role = 'control' AND n.revoked_at_ms IS NULL AND n.certificate_generation = c.certificate_generation
            """).first else { return nil }
        guard let cluster = row[0].flatMap(UUID.init(uuidString:)), let control = row[1].flatMap(UUID.init(uuidString:)),
              let epoch = row[2].flatMap(Int64.init), let generation = row[3].flatMap(Int64.init), let digest = row[4] else {
            throw ClusterWorkerRemovalError.invalidRecord
        }
        return ClusterWorkerRemovalAuthority(clusterUUID: cluster, controlNodeUUID: control, membershipEpoch: epoch,
                                             authorityGeneration: generation, authoritySHA256: digest)
    }

    private struct Node {
        let role: String
        let generation: Int64
        let revokedAt: Int64?
        let expiresAt: Int64?
        let requiresReauthorization: Bool
        let leaves: ClusterWorkerRemovalIntent.LeafPair?
    }

    private static func loadNode(_ nodeUUID: UUID, on connection: SQLiteConnection) throws -> Node? {
        guard let row = try connection.query("""
            SELECT role, certificate_generation, revoked_at_ms, leaf_expires_at_ms, requires_reauthorization,
                   server_certificate_sha256, client_certificate_sha256
            FROM cluster_nodes WHERE node_uuid = ?
            """, bindings: [.text(nodeUUID.uuidString.lowercased())]).first else { return nil }
        guard let role = row[0], let generation = row[1].flatMap(Int64.init) else {
            throw ClusterWorkerRemovalError.invalidRecord
        }
        let leaves = row[5].flatMap { server in row[6].map {
            ClusterWorkerRemovalIntent.LeafPair(serverSHA256: server, clientSHA256: $0)
        } }
        return Node(role: role, generation: generation, revokedAt: row[2].flatMap(Int64.init),
                    expiresAt: row[3].flatMap(Int64.init), requiresReauthorization: row[4] == "1", leaves: leaves)
    }

    private static func rotation(
        _ nodeUUID: UUID, generation: Int64, leaves: ClusterWorkerRemovalIntent.LeafPair,
        now: Int64, on connection: SQLiteConnection
    ) throws -> (scope: ClusterWorkerRemovalIntent.Rotation, expiry: Int64)? {
        guard let row = try connection.query("""
            SELECT rotation_uuid, server_sha256, client_sha256, expires_at_ms FROM cluster_control_certificate_rotations
            WHERE node_uuid = ? AND authority_generation = ? AND expires_at_ms > ?
                AND ((committed = 0 AND previous_server_sha256 = ? AND previous_client_sha256 = ?)
                OR (committed = 1 AND server_sha256 = ? AND client_sha256 = ?))
            """, bindings: [
                .text(nodeUUID.uuidString.lowercased()), .int64(generation), .int64(now),
                .text(leaves.serverSHA256), .text(leaves.clientSHA256), .text(leaves.serverSHA256), .text(leaves.clientSHA256)
            ]).first else { return nil }
        guard let id = row[0].flatMap(UUID.init(uuidString:)), let server = row[1], let client = row[2], let expiresAt = row[3].flatMap(Int64.init) else {
            throw ClusterWorkerRemovalError.invalidRecord
        }
        let pair = ClusterWorkerRemovalIntent.LeafPair(serverSHA256: server, clientSHA256: client)
        return pair.isValid ? (.init(id: id, leaves: pair), expiresAt) : nil
    }

    static func removal(for nodeUUID: UUID, on connection: SQLiteConnection) throws -> ClusterWorkerRemovalIntent? {
        guard let row = try connection.query("""
            SELECT r.intent_json, n.revoked_at_ms, c.cluster_uuid, c.control_node_uuid, c.membership_epoch
            FROM cluster_control_worker_removals r JOIN cluster_nodes n ON n.node_uuid = r.node_uuid
            LEFT JOIN cluster_identity c ON c.singleton = 1
            WHERE r.node_uuid = ? AND n.role = 'worker'
            """, bindings: [.text(nodeUUID.uuidString.lowercased())]).first else { return nil }
        guard let json = row[0], let epoch = row[4].flatMap(Int64.init) else {
            throw ClusterWorkerRemovalError.invalidRecord
        }
        let bytes = Data(json.utf8)
        guard let intent = try? JSONDecoder().decode(ClusterWorkerRemovalIntent.self, from: bytes) else {
            throw ClusterWorkerRemovalError.invalidRecord
        }
        try intent.validate()
        guard bytes == (try ControlPlaneCanonicalJSON.encode(intent)), intent.workerUUID == nodeUUID,
              row[1] == String(intent.revokedAtMilliseconds), row[2] == intent.clusterUUID.uuidString.lowercased(),
              row[3] == intent.controlNodeUUID.uuidString.lowercased(), epoch >= intent.revokedEpoch else {
            throw ClusterWorkerRemovalError.invalidRecord
        }
        return intent
    }

    private static func clearAuthorityAndProjections(node: String, timestamp: Int64, on connection: SQLiteConnection) throws {
        for table in ["cluster_secret_policy", "cluster_received_project_status", "cluster_service_endpoints",
                      "cluster_control_certificate_rotations", "cluster_recovery_worker_receipts"] {
            try connection.run("DELETE FROM \(table) WHERE node_uuid = ?", bindings: [.text(node)])
        }
        try connection.run("""
            DELETE FROM cluster_enrollment_public_receipts
            WHERE token_id IN (SELECT token_id FROM cluster_join_tokens WHERE bound_node_uuid = ?)
            """, bindings: [.text(node)])
        // Keep reservation rows so expiry cleanup can delete their exact Keychain items.
        try connection.run("""
            UPDATE cluster_join_tokens SET used_at_ms = MAX(issued_at_ms, ?)
            WHERE bound_node_uuid = ? AND used_at_ms IS NULL AND expires_at_ms > ?
            """, bindings: [.int64(timestamp), .text(node), .int64(timestamp)])
    }

    private static func milliseconds(_ date: Date) throws -> Int64 {
        guard let value = Int64(exactly: (date.timeIntervalSince1970 * 1_000).rounded(.down)), value >= 0 else {
            throw ClusterWorkerRemovalError.invalidClock
        }
        return value
    }
}
