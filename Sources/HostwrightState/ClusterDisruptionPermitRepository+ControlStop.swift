import Foundation
import HostwrightControlPlane
import HostwrightCore
import HostwrightRuntime

extension ClusterDisruptionPermitRepository {
    package enum ControlStopClaim: Equatable, Sendable { case unclaimed, newlyOpened, opened, expiredUnopened }

    package struct ControlStopContext: Sendable {
        package let assignment: ClusterAcceptedAssignment
        package let owner: OwnershipRecord
        package let preparation: ClusterControlRolloutPreparation
    }

    package func controlStopContext(
        wave: AuthorizedWave, dispatch: ClusterDisruptionDispatch, operation: ClusterInitialUpJournal.Entry,
        authority: ClusterWorkerRemovalAuthority, now: Date
    ) throws -> ControlStopContext {
        try withScope(operation, authority: authority, now: now, readOnly: true) { scope, timestamp, connection in
            try controlStopContext(wave: wave, dispatch: dispatch, scope: scope, authority: authority, timestamp: timestamp,
                                   rows: rows(in: scope, on: connection), on: connection)
        }
    }

    package func claimControlStop(
        wave: AuthorizedWave, dispatch: ClusterDisruptionDispatch, operation: ClusterInitialUpJournal.Entry,
        authority: ClusterWorkerRemovalAuthority, now: Date,
        observations: [ClusterDisruptionObservation]? = nil, open: Bool = false
    ) throws -> ControlStopClaim {
        try withScope(operation, authority: authority, now: now) { scope, timestamp, connection in
            let current = try rows(in: scope, on: connection)
            _ = try controlStopContext(wave: wave, dispatch: dispatch, scope: scope, authority: authority, timestamp: timestamp,
                                       rows: current, on: connection)
            let action = Self.controlStopAction
            let id = Self.controlStopID(dispatch)
            let digest = try wave.approval.sha256()
            let operationKey = operation.operationUUID.uuidString.lowercased()
            let expired = timestamp >= wave.expiresAtMilliseconds
            if let observations {
                guard !expired else { throw ClusterDisruptionPermitError.stalePermit }
                try ClusterNodeRepository.requireRolloutTarget(authority.controlNodeUUID, role: .control, now: timestamp, on: connection)
                let facts = try measureBudget(observations, scope: scope, authority: authority, timestamp: timestamp, on: connection)
                try requireAvailability(dispatch.permit.target, scope: scope, rows: current, facts: facts)
            }
            if let row = try connection.query("""
                SELECT planned_action_type, idempotency_key, plan_hash, status, payload_json_redacted FROM operation_ledger WHERE id = ?
                """, bindings: [.text(id)]).first {
                guard Array(row.prefix(3)) == [action, operationKey, digest],
                      let openedAt = row[4].flatMap(Int64.init), openedAt <= timestamp else {
                    throw ClusterDisruptionPermitError.stalePermit
                }
                if row[3] == "recorded", (dispatch.authorizedAtMilliseconds..<wave.expiresAtMilliseconds).contains(openedAt) {
                    return .opened
                }
                if row[3] == "expired", openedAt >= wave.expiresAtMilliseconds { return .expiredUnopened }
                throw ClusterDisruptionPermitError.stalePermit
            }
            guard open || expired else { return .unclaimed }
            guard expired || observations != nil else { throw ClusterDisruptionPermitError.invalidObservation }
            let stamp = ISO8601DateFormatter().string(from: now)
            try connection.run("""
                INSERT INTO operation_ledger (id, created_at, updated_at, planned_action_type, status, idempotency_key,
                    plan_hash, payload_json_redacted) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """, bindings: [.text(id), .text(stamp), .text(stamp), .text(action), .text(expired ? "expired" : "recorded"),
                                .text(operationKey), .text(digest), .text(String(timestamp))])
            return expired ? .expiredUnopened : .newlyOpened
        }
    }

    package func controlCandidate(
        wave: AuthorizedWave, dispatch: ClusterDisruptionDispatch, operation: ClusterInitialUpJournal.Entry,
        authority: ClusterWorkerRemovalAuthority, now: Date,
        recording candidate: ClusterWorkerRolloutPreparationRepository.Candidate? = nil
    ) throws -> ClusterWorkerRolloutPreparationRepository.Candidate? {
        try withScope(operation, authority: authority, now: now, readOnly: candidate == nil) { scope, timestamp, connection in
            let local = try controlStopContext(wave: wave, dispatch: dispatch, scope: scope, authority: authority, timestamp: timestamp,
                                               rows: rows(in: scope, on: connection), on: connection)
            let digest = try wave.approval.sha256()
            let opened = try connection.query("""
                SELECT payload_json_redacted FROM operation_ledger
                WHERE id = ? AND planned_action_type = ? AND status = 'recorded' AND idempotency_key = ? AND plan_hash = ?
                """, bindings: [.text(Self.controlStopID(dispatch)), .text(Self.controlStopAction), key(operation.operationUUID), .text(digest)])
            guard let value = opened.first?.first ?? nil, let openedAt = Int64(value), openedAt <= timestamp,
                  (dispatch.authorizedAtMilliseconds..<wave.expiresAtMilliseconds).contains(openedAt) else {
                throw ClusterDisruptionPermitError.stalePermit
            }
            func validate(_ witness: ClusterWorkerRolloutPreparationRepository.Candidate) throws {
                let ownership = witness.ownership
                let predecessor = local.owner
                guard ownership.resourceUUID == dispatch.replacementResourceUUID.uuidString.lowercased(),
                      ownership.projectUUID == operation.projectUUID.uuidString.lowercased(),
                      ownership.fencingToken == dispatch.permit.assignment.fencingToken.uuidString.lowercased(),
                      ownership.providerID == .appleContainerization, ownership.providerGeneration == predecessor.providerGeneration,
                      ownership.projectGeneration == predecessor.projectGeneration, ownership.resourceGeneration > predecessor.resourceGeneration,
                      witness.instanceUUID != local.preparation.nativePredecessorUUID,
                      witness.instanceUUID != dispatch.replacementResourceUUID, witness.instanceUUID != dispatch.previousResourceUUID,
                      RuntimeManagedResourceIdentity.isCurrentIdentifier(witness.resourceIdentifier) else {
                    throw ClusterAssignmentStateError.invalidBinding
                }
            }

            if let retained = try storedControlCandidate(dispatch, digest: digest, on: connection) {
                guard candidate == nil || candidate == retained else { throw ClusterAssignmentStateError.conflictingReplay }
                try validate(retained)
                return retained
            }
            guard let candidate else { return nil }
            try validate(candidate)
            let bytes = try ControlPlaneCanonicalJSON.encode(candidate)
            guard bytes.count <= 8_192 else { throw ClusterAssignmentStateError.invalidBinding }
            let permit = dispatch.permit.id.uuidString.lowercased()
            let action = Self.controlCandidateAction
            let id = HostwrightResourceUUID.legacy(kind: action, identifier: permit)
            let stamp = ISO8601DateFormatter().string(from: now)
            try connection.run("""
                INSERT INTO operation_ledger (id, created_at, updated_at, planned_action_type, status, idempotency_key,
                    plan_hash, payload_json_redacted) VALUES (?, ?, ?, ?, 'recorded', ?, ?, ?)
                """, bindings: [.text(id), .text(stamp), .text(stamp), .text(action), .text(permit), .text(digest),
                                .text(String(decoding: bytes, as: UTF8.self))])
            return candidate
        }
    }

    private static let controlCandidateAction = "cluster.control-rollout.candidate-created"

    func storedControlCandidate(_ dispatch: ClusterDisruptionDispatch, digest: String, on connection: SQLiteConnection) throws
        -> ClusterWorkerRolloutPreparationRepository.Candidate? {
        let action = Self.controlCandidateAction
        let permit = dispatch.permit.id.uuidString.lowercased()
        let id = HostwrightResourceUUID.legacy(kind: action, identifier: permit)
        guard let row = try connection.query("""
            SELECT planned_action_type, status, idempotency_key, plan_hash,
                CASE WHEN length(CAST(payload_json_redacted AS BLOB)) BETWEEN 1 AND 8192 THEN payload_json_redacted END
            FROM operation_ledger WHERE id = ?
            """, bindings: [.text(id)]).first else { return nil }
        guard let payload = row[4], row == [action, "recorded", permit, digest, payload],
              let retained = try? JSONDecoder().decode(ClusterWorkerRolloutPreparationRepository.Candidate.self, from: Data(payload.utf8)),
              try ControlPlaneCanonicalJSON.encode(retained) == Data(payload.utf8) else {
            throw ClusterAssignmentStateError.conflictingReplay
        }
        return retained
    }

    static let controlStopAction = "cluster.control-rollout.stop"

    static func controlStopID(_ dispatch: ClusterDisruptionDispatch) -> String {
        HostwrightResourceUUID.legacy(kind: controlStopAction, identifier: dispatch.permit.id.uuidString.lowercased())
    }

    func controlStopContext(
        wave: AuthorizedWave, dispatch: ClusterDisruptionDispatch, scope: Scope, authority: ClusterWorkerRemovalAuthority,
        timestamp: Int64, rows: [Row], on connection: SQLiteConnection
    ) throws -> ControlStopContext {
        let permit = dispatch.permit
        let approval = wave.approval
        try approval.requireScope(scope.operation, authority: authority)
        try ClusterInitialUpJournal.requireCurrentOperator(approval.subjectID, generation: approval.operatorGeneration, on: connection)
        guard permit.target.nodeUUID == authority.controlNodeUUID, rows.contains(where: { $0.dispatch == dispatch && !$0.completed }),
              try loadWave(approval.sha256(), scope: scope, rows: rows, timestamp: timestamp, on: connection) == wave,
              let local = wave.targets.first(where: { $0.dispatch == dispatch })?.controlPreparation,
              let approved = approval.targets.first(where: {
                  $0.placement.identifier(projectUUID: permit.target.projectUUID) == permit.target.placementID.uuidString.lowercased()
              }),
              try ClusterInitialUpJournal.loadReplacement(project: scope.operation.projectUUID, authority: authority, on: connection) == nil else {
            throw ClusterDisruptionPermitError.stalePermit
        }
        try requireCurrentGeneration(permit.target, on: connection)
        let owner = try local.requireCurrent(approved, operation: scope.operation, placementID: permit.target.placementID, on: connection)
        let assignment = ClusterAcceptedAssignment(binding: permit.assignment, inputs: scope.operation.inputs,
            nodeUUID: authority.controlNodeUUID, controlNodeUUID: authority.controlNodeUUID, clusterOperationUUID: scope.operation.operationUUID)
        return .init(assignment: assignment, owner: owner, preparation: local)
    }
}
