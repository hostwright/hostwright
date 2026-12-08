import Foundation
import HostwrightCore

package enum ClusterRunSecretBindingError: Error, Equatable, Sendable, StateTransactionPreservedError {
    case invalidScope, notInstalled, notRevoked
}

package struct ClusterRunSecretBinding: Encodable, Equatable, Sendable {
    package let operationUUID: UUID
    package let workloadUUID: UUID
    package let name: String
    package let storageUUID: UUID

    package init(operationUUID: UUID, workloadUUID: UUID, name: String) throws {
        guard name.wholeMatch(of: /[A-Za-z_][A-Za-z0-9_.-]{0,127}/) != nil,
              workloadUUID != operationUUID,
              let storage = UUID(uuidString: HostwrightResourceUUID.legacy(kind: "cluster-run-secret",
                identifier: "\(operationUUID.uuidString.lowercased())/\(workloadUUID.uuidString.lowercased())/\(name)")) else {
            throw ClusterRunSecretBindingError.invalidScope
        }
        self.operationUUID = operationUUID
        self.workloadUUID = workloadUUID
        self.name = name
        storageUUID = storage
    }

    static func requireInstalled(_ intent: ClusterWorkerRunIntent, on connection: SQLiteConnection) throws {
        let bindings = try intent.secretBindings()
        let actual = try rows(intent, on: connection)
        guard actual == bindings.map({ [$0.name, "installed"] }) else {
            throw ClusterRunSecretBindingError.notInstalled
        }
    }

    static func requireRevoked(_ intent: ClusterWorkerRunIntent, on connection: SQLiteConnection) throws {
        let bindings = try intent.secretBindings()
        let actual = try rows(intent, on: connection)
        guard actual == bindings.map({ [$0.name, "revoked"] }) else {
            throw ClusterRunSecretBindingError.notRevoked
        }
    }

    private static func rows(_ intent: ClusterWorkerRunIntent, on connection: SQLiteConnection) throws -> [[String?]] {
        try connection.query("""
            SELECT name, CASE WHEN workload_uuid = ? THEN phase END
            FROM cluster_ephemeral_run_secrets WHERE operation_uuid = ? ORDER BY name
            """, bindings: [.text(intent.ownership.resourceUUID), .text(intent.operationUUID.uuidString.lowercased())])
    }

    func reserve(on connection: SQLiteConnection) throws {
        try connection.run("""
            INSERT INTO cluster_ephemeral_run_secrets (operation_uuid, workload_uuid, name, phase) VALUES (?, ?, ?, 'reserved')
            """, bindings: key)
    }

    func transition(from expected: [String], to phase: String, on connection: SQLiteConnection) throws {
        let row = try connection.query("""
            SELECT phase FROM cluster_ephemeral_run_secrets WHERE operation_uuid = ? AND workload_uuid = ? AND name = ?
            """, bindings: key)
        guard row.count == 1, let current = row[0][0], expected.contains(current) || current == phase else {
            throw ClusterRunSecretBindingError.invalidScope
        }
        if current == phase { return }
        try connection.run("""
            UPDATE cluster_ephemeral_run_secrets SET phase = ?
            WHERE operation_uuid = ? AND workload_uuid = ? AND name = ? AND phase = ?
            """, bindings: [.text(phase)] + key + [.text(current)])
        guard try connection.query("SELECT changes()") == [["1"]] else {
            throw ClusterRunSecretBindingError.invalidScope
        }
    }

    private var key: [SQLiteValue] {
        [.text(operationUUID.uuidString.lowercased()), .text(workloadUUID.uuidString.lowercased()), .text(name)]
    }
}
