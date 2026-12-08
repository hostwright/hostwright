import Foundation

package struct ClusterReplicaExecReceiptRepository: Sendable {
    private let store: SQLiteStateStore

    package init(store: SQLiteStateStore) {
        self.store = store
    }

    package func claim(request: String, operation: String, plan: String, requestDigest: String, timestamp: String) throws -> Bool {
        try store.withValidatedConnection { connection in
            try connection.run("""
                INSERT INTO operation_ledger (id, created_at, updated_at, planned_action_type, status,
                    idempotency_key, plan_hash, payload_json_redacted)
                VALUES (?, ?, ?, 'cluster.exec', 'recorded', ?, ?, json_object('clusterOperationUUID', ?, 'requestSHA256', ?))
                ON CONFLICT(id) DO NOTHING
                """, bindings: [.text(request), .text(timestamp), .text(timestamp), .text(request), .text(plan), .text(operation), .text(requestDigest)])
            return try connection.query("SELECT changes()").first?.first == "1"
        }
    }

    package func finish(request: String, succeeded: Bool, timestamp: String) throws {
        try store.withValidatedConnection { connection in
            try connection.run("""
                UPDATE operation_ledger SET status = ?, updated_at = ?
                WHERE id = ? AND planned_action_type = 'cluster.exec' AND status = 'recorded'
                """, bindings: [.text(succeeded ? "succeeded" : "failed"), .text(timestamp), .text(request)])
            guard try connection.query("SELECT changes()").first?.first == "1" else {
                throw ClusterAssignmentStateError.staleAssignment
            }
        }
    }
}
