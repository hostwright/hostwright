import Foundation
import HostwrightControlPlane

extension ClusterDisruptionPermitRepository {
    package func latestAbandonedApproval(
        operation: ClusterInitialUpJournal.Entry, authority: ClusterWorkerRemovalAuthority, now: Date
    ) throws -> String? {
        try withScope(operation, authority: authority, now: now, readOnly: true) { _, _, connection in
            try latestAbandonedApproval(operation.operationUUID, on: connection)
        }
    }

    func latestAbandonedApproval(_ operation: UUID, on connection: SQLiteConnection) throws -> String? {
        try connection.query("""
            SELECT plan_hash FROM operation_ledger
            WHERE planned_action_type = ? AND idempotency_key = ? AND status = 'abandoned'
            ORDER BY rowid DESC LIMIT 1
            """, bindings: [.text(AuthorizedWave.action), key(operation)]).first?.first ?? nil
    }

    package func abandonExpiredWave(
        _ wave: AuthorizedWave, proofs: [UUID: ClusterWorkerRolloutPreparationRepository.UnopenedExpiry],
        operation: ClusterInitialUpJournal.Entry, authority: ClusterWorkerRemovalAuthority, now: Date
    ) throws {
        try withScope(operation, authority: authority, now: now) { scope, timestamp, connection in
            let digest = try wave.approval.sha256()
            let current = try rows(in: scope, on: connection)
            let workerCount = wave.dispatches.filter { $0.permit.target.nodeUUID != authority.controlNodeUUID }.count
            guard timestamp >= wave.expiresAtMilliseconds, proofs.count == workerCount,
                  try loadWave(digest, scope: scope, rows: current, timestamp: timestamp, on: connection) == wave else {
                throw ClusterDisruptionPermitError.stalePermit
            }
            try wave.approval.requireScope(operation, authority: authority)
            try ClusterInitialUpJournal.requireCurrentOperator(wave.approval.subjectID, generation: wave.approval.operatorGeneration, on: connection)
            let receipts = try wave.dispatches.compactMap { dispatch -> ClusterWorkerRolloutPreparationRepository.UnopenedExpiry? in
                let permit = dispatch.permit
                if permit.target.nodeUUID == authority.controlNodeUUID {
                    _ = try controlStopContext(wave: wave, dispatch: dispatch, scope: scope, authority: authority, timestamp: timestamp,
                                               rows: current, on: connection)
                    let query = try connection.query("""
                        SELECT payload_json_redacted FROM operation_ledger
                        WHERE id = ? AND planned_action_type = ? AND status = 'expired' AND idempotency_key = ? AND plan_hash = ?
                        """, bindings: [.text(Self.controlStopID(dispatch)), .text(Self.controlStopAction), key(operation.operationUUID), .text(digest)])
                    guard let payload = query.first?.first ?? nil, let expiredAt = Int64(payload),
                          (wave.expiresAtMilliseconds...timestamp).contains(expiredAt) else { throw ClusterDisruptionPermitError.stalePermit }
                    return nil
                }
                let authorization = try ClusterWorkerRolloutPreparation.Authorization(wave: wave, dispatch: dispatch)
                guard current.contains(where: { $0.dispatch == dispatch && !$0.completed }), let proof = proofs[permit.id],
                      proof.recordedAtMilliseconds > 0,
                      proof.recordedAtMilliseconds - timestamp <= ClusterDependencyFactRepository.maximumClockLeadMilliseconds else {
                    throw ClusterDisruptionPermitError.stalePermit
                }
                try proof.requireMatches(authorization)
                try ClusterWorkerRemovalRepository.requireActiveWorker(permit.target.nodeUUID, authority: authority,
                    presentedLeaf: .server(authorization.serverSHA256), nowMilliseconds: timestamp, on: connection)
                try requireCurrentGeneration(permit.target, on: connection)
                return proof
            }
            for dispatch in wave.dispatches {
                try connection.run("DELETE FROM cluster_disruption_permits WHERE permit_uuid = ?", bindings: [key(dispatch.permit.id)])
            }
            let payload = try ControlPlaneCanonicalJSON.encode(AbandonedWave(wave: wave, unopenedExpiryReceipts: receipts))
            try connection.run("""
                UPDATE operation_ledger SET status = 'abandoned', updated_at = ?, payload_json_redacted = ? WHERE id = ?
                """, bindings: [.text(ISO8601DateFormatter().string(from: now)), .text(String(decoding: payload, as: UTF8.self)),
                                 .text(AuthorizedWave.id(digest))])
        }
    }

    private struct AbandonedWave: Encodable {
        let wave: AuthorizedWave
        let unopenedExpiryReceipts: [ClusterWorkerRolloutPreparationRepository.UnopenedExpiry]
    }
}
