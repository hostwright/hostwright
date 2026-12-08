import Foundation
import HostwrightCore

package struct ClusterSecretPolicyScope: Equatable, Sendable {
    package let nodeUUID: UUID
    package let projectUUID: UUID?

    package init(nodeUUID: UUID, projectUUID: UUID?) {
        self.nodeUUID = nodeUUID
        self.projectUUID = projectUUID
    }
}

package enum ClusterSecretPolicyError: Error, Equatable, Sendable, StateTransactionPreservedError {
    case targetUnavailable
}

package struct ClusterSecretPolicyRepository: Sendable {
    private let store: SQLiteStateStore
    private static let eligibleWorker = """
        role = 'worker' AND revoked_at_ms IS NULL AND requires_reauthorization = 0 AND certificate_generation = ?
        """

    package init(store: SQLiteStateStore) {
        self.store = store
    }

    package func resolve(node identifier: String, project: String?) throws -> ClusterSecretPolicyScope {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                guard let control = try ClusterWorkerRemovalRepository.controlAuthority(connection) else {
                    throw ClusterSecretPolicyError.targetUnavailable
                }
                let id = UUID(uuidString: identifier).map(Self.key) ?? .null
                let row = try connection.query("""
                    SELECT CASE WHEN \(Self.eligibleWorker) THEN node_uuid END
                    FROM cluster_nodes WHERE node_uuid = ? OR name = ? ORDER BY node_uuid = ? DESC LIMIT 1
                    """, bindings: [.int64(control.authorityGeneration), id, .text(identifier.lowercased()), id]).first
                guard let node = row?[0].flatMap(UUID.init(uuidString:)) else {
                    throw ClusterSecretPolicyError.targetUnavailable
                }
                return ClusterSecretPolicyScope(nodeUUID: node, projectUUID: try project.map {
                    try Self.projectUUID($0, authority: control, on: connection)
                })
            }
        }
    }

    package func set(allowed: Bool, scope: ClusterSecretPolicyScope) throws {
        try StateUpgradeService(store: store).withSerializedLifecycleMutation(lockWaitMilliseconds: 30_000) {
            try Task.checkCancellation()
            try store.withValidatedConnection { connection in
                try connection.transaction {
                    guard let control = try ClusterWorkerRemovalRepository.controlAuthority(connection),
                          try connection.query("""
                            SELECT 1 FROM cluster_nodes WHERE node_uuid = ? AND \(Self.eligibleWorker)
                            """, bindings: [Self.key(scope.nodeUUID), .int64(control.authorityGeneration)]) == [["1"]] else {
                        throw ClusterSecretPolicyError.targetUnavailable
                    }
                    if let project = scope.projectUUID {
                        guard try Self.isRegisteredProject(project, authority: control, on: connection) else {
                            throw ClusterSecretPolicyError.targetUnavailable
                        }
                    }
                    if !allowed && scope.projectUUID == nil {
                        try connection.run("DELETE FROM cluster_secret_policy WHERE node_uuid = ?", bindings: [Self.key(scope.nodeUUID)])
                        return
                    }
                    try connection.run("""
                        INSERT INTO cluster_secret_policy(node_uuid, project_uuid, authorized_epoch, allowed) VALUES (?, ?, ?, ?)
                        ON CONFLICT DO UPDATE SET authorized_epoch = excluded.authorized_epoch, allowed = excluded.allowed
                        """, bindings: [
                            Self.key(scope.nodeUUID), scope.projectUUID.map(Self.key) ?? .null,
                            .int64(control.membershipEpoch), .int(allowed ? 1 : 0)
                        ])
                }
            }
        }
    }

    package func allowsWorker(_ nodeUUID: UUID, projectUUID: UUID, now: Date = Date()) throws -> Bool {
        try allowsWorker(nodeUUID, projectUUID: projectUUID, requireRegisteredProject: true, now: now)
    }

    package func allowsInitialPlacement(
        _ nodeUUID: UUID, projectUUID: UUID, projectName: String, now: Date = Date()
    ) throws -> Bool {
        guard UUID(uuidString: HostwrightResourceUUID.legacy(kind: "project", identifier: "project-\(projectName)")) == projectUUID else {
            return false
        }
        return try allowsWorker(nodeUUID, projectUUID: projectUUID, requireRegisteredProject: false, now: now)
    }

    private func allowsWorker(_ nodeUUID: UUID, projectUUID: UUID, requireRegisteredProject: Bool, now: Date) throws -> Bool {
        guard let timestamp = ClusterNodeRepository.milliseconds(now) else { return false }
        return try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                guard let control = try ClusterWorkerRemovalRepository.controlAuthority(connection),
                      try !requireRegisteredProject || Self.isRegisteredProject(projectUUID, authority: control, on: connection),
                      try connection.query("""
                        SELECT 1 FROM cluster_nodes WHERE node_uuid = ? AND \(Self.eligibleWorker)
                          AND leaf_expires_at_ms > ? AND server_certificate_sha256 IS NOT NULL
                          AND client_certificate_sha256 IS NOT NULL
                        """, bindings: [Self.key(nodeUUID), .int64(control.authorityGeneration), .int64(timestamp)]) == [["1"]] else {
                    return false
                }
                let policy = try connection.query("""
                    SELECT allowed, authorized_epoch FROM cluster_secret_policy
                    WHERE node_uuid = ? AND (project_uuid = ? OR project_uuid IS NULL)
                    ORDER BY project_uuid IS NULL LIMIT 1
                    """, bindings: [Self.key(nodeUUID), Self.key(projectUUID)]).first
                guard let policy, policy[0] == "1", let epoch = policy[1].flatMap(Int64.init) else { return false }
                return epoch <= control.membershipEpoch
            }
        }
    }

    private static func projectUUID(
        _ identifier: String, authority: ClusterWorkerRemovalAuthority, on connection: SQLiteConnection
    ) throws -> UUID {
        let project = identifier.hasPrefix("project-") ? identifier : "project-\(identifier)"
        let rows = try connection.query("""
            SELECT resource_uuid FROM projects WHERE id = ? OR resource_uuid = ?
            """, bindings: [.text(project), UUID(uuidString: identifier).map(key) ?? .null])
        if rows.count == 1, let found = rows.first?[0].flatMap(UUID.init(uuidString:)) {
            return found
        }
        guard rows.isEmpty, let proposed = UUID(uuidString: identifier)
                  ?? UUID(uuidString: HostwrightResourceUUID.legacy(kind: "project", identifier: project)),
              try isRegisteredProject(proposed, authority: authority, on: connection) else {
            throw ClusterSecretPolicyError.targetUnavailable
        }
        return proposed
    }

    private static func isRegisteredProject(
        _ id: UUID, authority: ClusterWorkerRemovalAuthority, on connection: SQLiteConnection
    ) throws -> Bool {
        if try connection.query("SELECT 1 FROM projects WHERE resource_uuid = ?", bindings: [key(id)]) == [["1"]] {
            return true
        }
        return try connection.query("""
            SELECT 1 FROM cluster_operation_groups
            WHERE project_uuid = ? AND direction = 'start' AND lifecycle_command = 'up'
              AND json_extract(execution_options_json, '$.initialUpVersion') = 1
              AND lower(json_extract(execution_options_json, '$.clusterUUID')) = ?
              AND json_extract(execution_options_json, '$.authoritySHA256') = ?
              AND json_extract(execution_options_json, '$.certificateGeneration') = ?
            LIMIT 1
            """, bindings: [key(id), key(authority.clusterUUID), .text(authority.authoritySHA256), .int64(authority.authorityGeneration)]) == [["1"]]
    }

    private static func key(_ id: UUID) -> SQLiteValue { .text(id.uuidString.lowercased()) }
}
