import Foundation
import HostwrightObservability

package struct ClusterRestoreAuthorityProof: Equatable, Sendable {
    package let recoveryUUID: UUID
    package let clusterUUID: UUID
    package let controlNodeUUID: UUID
    package let generation: Int64
    package let authoritySHA256: String

    package init(recoveryUUID: UUID, clusterUUID: UUID, controlNodeUUID: UUID, generation: Int64, authoritySHA256: String) {
        self.recoveryUUID = recoveryUUID
        self.clusterUUID = clusterUUID
        self.controlNodeUUID = controlNodeUUID
        self.generation = generation
        self.authoritySHA256 = authoritySHA256
    }
}

package enum ClusterRestoreReleaseError: Error, Equatable, Sendable, StateTransactionPreservedError {
    case recoveryUnavailable, authorityMismatch, unavailableWorker, incompleteInventory, epochExhausted
}

package struct ClusterRestoreReleaseRepository: Sendable {
    private struct State {
        let proof: ClusterRestoreAuthorityProof
        let epoch: Int64
        let held: Bool
    }

    private let store: SQLiteStateStore

    package init(store: SQLiteStateStore) { self.store = store }

    package func authority(recovery: UUID) throws -> ClusterRestoreAuthorityProof {
        try store.withValidatedConnection(readOnly: true) { connection in
            try state(recovery: recovery, on: connection).proof
        }
    }

    package func release(proof: ClusterRestoreAuthorityProof, acknowledgeOffline: Set<UUID>) throws -> Int64 {
        try store.withValidatedConnection { connection in
            try connection.transaction {
                let current = try state(recovery: proof.recoveryUUID, on: connection)
                guard current.proof == proof else { throw ClusterRestoreReleaseError.authorityMismatch }
                guard current.held else { return current.epoch }
                let workers = try connection.query("""
                    SELECT worker.node_uuid, receipt.node_membership_epoch, receipt.next_project_uuid, worker.requires_reauthorization
                    FROM cluster_nodes AS worker
                    LEFT JOIN cluster_recovery_worker_receipts AS receipt
                        ON receipt.node_uuid = worker.node_uuid AND receipt.recovery_uuid = ?
                    WHERE worker.role = 'worker' AND worker.revoked_at_ms IS NULL
                    ORDER BY worker.node_uuid
                    """, bindings: [.text(key(proof.recoveryUUID))])
                var unresolved = Set<UUID>()
                var highestEpoch = current.epoch
                for row in workers {
                    guard let node = row[0].flatMap(UUID.init(uuidString:)), row[2] == nil, row[3] == "1" else {
                        throw ClusterRestoreReleaseError.incompleteInventory
                    }
                    if let raw = row[1] {
                        guard let epoch = Int64(raw), epoch > 0 else { throw ClusterRestoreReleaseError.incompleteInventory }
                        highestEpoch = max(highestEpoch, epoch)
                    } else {
                        unresolved.insert(node)
                    }
                }
                guard acknowledgeOffline == unresolved else { throw ClusterRestoreReleaseError.incompleteInventory }
                let epoch = try successorEpoch(highestEpoch)
                try connection.run("""
                    UPDATE cluster_identity SET recovery_hold = 0, membership_epoch = ?
                    WHERE singleton = 1 AND recovery_hold = 1 AND recovery_uuid = ? AND membership_epoch = ?
                    """, bindings: [.int64(epoch), .text(key(proof.recoveryUUID)), .int64(current.epoch)])
                guard try connection.query("SELECT changes()") == [["1"]] else { throw ClusterRestoreReleaseError.recoveryUnavailable }
                return epoch
            }
        }
    }

    package func retainedServerPin(node: UUID, proof: ClusterRestoreAuthorityProof) throws -> String {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                let current = try state(recovery: proof.recoveryUUID, on: connection)
                guard current.proof == proof else { throw ClusterRestoreReleaseError.authorityMismatch }
                guard !current.held else { throw ClusterRestoreReleaseError.recoveryUnavailable }
                guard let pin = try connection.query("""
                    SELECT server_certificate_sha256 FROM cluster_nodes
                    WHERE node_uuid = ? AND role = 'worker' AND revoked_at_ms IS NULL AND certificate_generation = ?
                    """, bindings: [.text(key(node)), .int64(proof.generation)]).first?[0] else {
                    throw ClusterRestoreReleaseError.unavailableWorker
                }
                return pin
            }
        }
    }

    package func reauthorize(
        node: UUID, expectedServerSHA256: String, proof: ClusterRestoreAuthorityProof, now: Date = Date()
    ) throws -> Int64 {
        guard let timestamp = ClusterNodeRepository.milliseconds(now) else { throw ClusterRestoreReleaseError.unavailableWorker }
        return try store.withValidatedConnection { connection in
            try connection.transaction {
                let current = try state(recovery: proof.recoveryUUID, on: connection)
                guard current.proof == proof else { throw ClusterRestoreReleaseError.authorityMismatch }
                guard !current.held else { throw ClusterRestoreReleaseError.recoveryUnavailable }
                let worker = try connection.query("""
                    SELECT worker.requires_reauthorization, receipt.node_membership_epoch
                    FROM cluster_nodes AS worker
                    JOIN cluster_recovery_worker_receipts AS receipt
                        ON receipt.node_uuid = worker.node_uuid AND receipt.recovery_uuid = ? AND receipt.next_project_uuid IS NULL
                    WHERE worker.node_uuid = ? AND worker.role = 'worker' AND worker.revoked_at_ms IS NULL
                        AND worker.certificate_generation = ? AND worker.leaf_expires_at_ms > ?
                        AND worker.server_certificate_sha256 = ? AND worker.client_certificate_sha256 IS NOT NULL
                    """, bindings: [.text(key(proof.recoveryUUID)), .text(key(node)), .int64(proof.generation), .int64(timestamp),
                                      .text(expectedServerSHA256)]).first
                guard let worker, let requiresReauthorization = worker[0], ["0", "1"].contains(requiresReauthorization),
                      let workerEpoch = worker[1].flatMap(Int64.init), workerEpoch > 0 else {
                    throw ClusterRestoreReleaseError.unavailableWorker
                }
                guard requiresReauthorization == "1" else { return current.epoch }
                let epoch = try successorEpoch(max(current.epoch, workerEpoch))
                try connection.run("UPDATE cluster_identity SET membership_epoch = ? WHERE singleton = 1", bindings: [.int64(epoch)])
                try connection.run("UPDATE cluster_nodes SET requires_reauthorization = 0 WHERE node_uuid = ?", bindings: [.text(key(node))])
                let event = try EventLedger.clusterRecord(
                    .nodeReauthorized, operation: ClusterOperationContext(clusterOperationUUID: proof.recoveryUUID), nodeUUID: node, timestamp: now
                )
                try EventLedger.insert(event.redacted(), on: connection)
                return epoch
            }
        }
    }

    private func state(recovery: UUID, on connection: SQLiteConnection) throws -> State {
        let rows = try connection.query("""
            SELECT identity.cluster_uuid, identity.control_node_uuid, identity.certificate_generation,
                   identity.ca_certificate_sha256, identity.membership_epoch, identity.recovery_hold
            FROM cluster_identity AS identity
            JOIN cluster_nodes AS control ON control.node_uuid = identity.control_node_uuid
              AND control.role = 'control' AND control.revoked_at_ms IS NULL
              AND control.certificate_generation = identity.certificate_generation
            WHERE identity.singleton = 1 AND identity.recovery_uuid = ?
            """, bindings: [.text(key(recovery))])
        guard rows.count == 1, let row = rows.first, let cluster = row[0].flatMap(UUID.init(uuidString:)),
              let control = row[1].flatMap(UUID.init(uuidString:)), let generation = row[2].flatMap(Int64.init),
              let ca = row[3], let epoch = row[4].flatMap(Int64.init), let held = row[5], ["0", "1"].contains(held) else {
            throw ClusterRestoreReleaseError.recoveryUnavailable
        }
        return State(proof: .init(recoveryUUID: recovery, clusterUUID: cluster, controlNodeUUID: control,
                                 generation: generation, authoritySHA256: ca), epoch: epoch, held: held == "1")
    }

    private func successorEpoch(_ epoch: Int64) throws -> Int64 {
        guard epoch < Int64.max else { throw ClusterRestoreReleaseError.epochExhausted }
        return epoch + 1
    }

    private func key(_ id: UUID) -> String { id.uuidString.lowercased() }
}
