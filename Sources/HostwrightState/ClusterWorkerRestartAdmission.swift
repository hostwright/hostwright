import Foundation
import HostwrightCore
import HostwrightRuntime

package struct ClusterWorkerRestartAdmission: Sendable {
    package struct Scope: Sendable {
        let credential: ClusterWorkerMembershipRepository.Credential
        let assignment: ClusterAcceptedAssignment
        let lineage: [ClusterAcceptedAssignment]
        let group: OperationGroupRecord
        let owner: OwnershipRecord
        let exit: RuntimeExitedInstance
        package let operationID: String

        package init(
            credential: ClusterWorkerMembershipRepository.Credential, assignment: ClusterAcceptedAssignment,
            lineage: [ClusterAcceptedAssignment], group: OperationGroupRecord, owner: OwnershipRecord, exit: RuntimeExitedInstance
        ) {
            self.credential = credential
            self.assignment = assignment
            self.lineage = lineage
            self.group = group
            self.owner = owner
            self.exit = exit
            // A verified successor can retain the same exited instance across assignment generations.
            operationID = HostwrightResourceUUID.legacy(
                kind: "cluster-worker-exited-restart",
                identifier: [(lineage.last ?? assignment).binding.assignmentUUID.uuidString.lowercased(),
                             owner.resourceUUID, exit.runtimeInstanceID].joined(separator: ":")
            )
        }
    }

    private let store: SQLiteStateStore

    package init(store: SQLiteStateStore) { self.store = store }

    package func isPlacementHeld(_ scope: Scope) throws -> Bool {
        try store.withValidatedConnection(readOnly: true) { connection in
            try Self.hasOpenedDisruption(scope, on: connection)
        }
    }

    package func hasAttempt(_ operationID: String) throws -> Bool {
        try store.withValidatedConnection(readOnly: true) {
            try Self.attemptExists(operationID, on: $0)
        }
    }

    package func reserve(
        _ scope: Scope, state: RestartPolicyStateRecord, history: RestartAttemptHistoryRecord,
        projectWindowStart: String
    ) throws -> Bool {
        let state = state.redacted()
        let history = history.redacted()
        guard history.admitted, history.operationID == scope.operationID, history.id == scope.operationID,
              history.projectID == scope.owner.projectID, history.serviceName == scope.owner.serviceName,
              history.projectID == state.projectID, history.serviceName == state.serviceName,
              history.policySHA256 == state.policySHA256, history.releaseGeneration == state.releaseGeneration,
              history.attemptNumber == state.attemptCount, history.attemptNumber > 0, history.attemptNumber <= state.maxAttempts
        else { throw ClusterAssignmentStateError.invalidBinding }

        return try store.withValidatedConnection { connection in
            try connection.transaction {
                try requireCurrent(scope, on: connection)
                guard try !Self.attemptExists(history.id, on: connection) else { return false }
                let result = try connection.query(
                    """
                    SELECT COUNT(*) FROM restart_attempt_history
                    WHERE project_id = ? AND admitted = 1 AND occurred_at >= ?
                    """,
                    bindings: [.text(history.projectID), .text(projectWindowStart)]
                )
                guard let rawCount = result.first?.first ?? nil, let count = Int(rawCount),
                      count < state.projectMaxAttempts, history.projectAttemptNumber == count + 1 else { return false }
                try requireCurrentRestartReleaseGeneration(state, on: connection)
                try saveRestartPolicyState(state, on: connection)
                try insertRestartAttempt(history, on: connection)
                try connection.run(
                    """
                    INSERT OR IGNORE INTO cluster_assignment_restart_permissions (assignment_uuid, resource_uuid)
                    VALUES (?, ?)
                    """,
                    bindings: permissionBindings(scope)
                )
                return true
            }
        }
    }

    package func claim(_ scope: Scope) throws -> Bool {
        try store.withValidatedConnection { connection in
            try connection.transaction {
                try requireAdmitted(scope, on: connection)
                try connection.run(
                    "DELETE FROM cluster_assignment_restart_permissions WHERE assignment_uuid = ? AND resource_uuid = ?",
                    bindings: permissionBindings(scope)
                )
                return try connection.query("SELECT changes()") == [["1"]]
            }
        }
    }

    package func isClaimPending(_ scope: Scope) throws -> Bool {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                // A consumed permission is terminal for this exit even if its historical budget state has changed.
                guard try Self.claimIsPending(permissionBindings(scope), on: connection) else { return false }
                try requireAdmitted(scope, on: connection)
                return true
            }
        }
    }

    package func requireClaimed(_ scope: Scope) throws {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try requireAdmitted(scope, on: connection)
                guard try !Self.claimIsPending(permissionBindings(scope), on: connection) else {
                    throw ClusterAssignmentStateError.invalidAuthority
                }
            }
        }
    }

    private static func claimIsPending(_ bindings: [SQLiteValue], on connection: SQLiteConnection) throws -> Bool {
        try connection.query(
            """
            SELECT 1 FROM cluster_assignment_restart_permissions
            WHERE assignment_uuid = ? AND resource_uuid = ?
            """,
            bindings: bindings
        ) == [["1"]]
    }

    private func requireAdmitted(_ scope: Scope, on connection: SQLiteConnection) throws {
        try requireCurrent(scope, on: connection)
        let budget = try connection.query(
            """
            SELECT 1 FROM restart_attempt_history AS attempt
            JOIN restart_policy_state AS policy USING (project_id, service_name, release_generation, policy_sha256)
            WHERE attempt.id = ? AND attempt.operation_id = ? AND attempt.admitted = 1
                AND policy.attempt_count = attempt.attempt_number AND policy.status = 'backingOff'
            """,
            bindings: [.text(scope.operationID), .text(scope.operationID)]
        )
        guard budget == [["1"]] else { throw ClusterAssignmentStateError.invalidAuthority }
    }

    private func requireCurrent(_ scope: Scope, on connection: SQLiteConnection) throws {
        let assignment = scope.assignment
        let owner = scope.owner
        let group = scope.group
        guard scope.exit.isValid, let source = scope.lineage.last,
              try ClusterWorkerAssignmentJournal(store: store)
                .restartLineage(for: assignment, credential: scope.credential, on: connection) == scope.lineage else {
            throw ClusterAssignmentStateError.invalidAuthority
        }
        let binding = source.binding
        guard group.status == .succeeded, group.checkpoint == "verified", group.groupKind == "lifecycle-v1",
              group.plannedActionType == "up", group.groupIdempotencyKey == binding.nodePlanSHA256,
              group.operationID == source.clusterOperationUUID.uuidString.lowercased(),
              group.planHash == binding.nodePlanSHA256, group.fencingToken == binding.fencingToken.uuidString.lowercased(),
              let projectID = group.projectID, owner.projectID == projectID,
              owner.identityVersion == RuntimeManagedResourceIdentity.currentVersion,
              owner.projectResourceUUID == binding.projectUUID.uuidString.lowercased(), owner.fencingToken == group.fencingToken,
              let placement = owner.clusterPlacement, placement.nodeUUID == assignment.nodeUUID, let service = owner.serviceName,
              RuntimeProviderBinding.stableID(for: owner.runtimeAdapter) == .appleContainerization,
              try OwnershipAuthorityMetadata.decode(from: owner.metadataJSONRedacted)?.deletionTimestamp == nil,
              try ClusterOwnershipPlacement.containers(projectUUID: binding.projectUUID, nodeUUID: assignment.nodeUUID, on: connection)
                .filter({ $0.clusterPlacement == placement && $0.serviceName == service }) == [owner]
        else { throw ClusterAssignmentStateError.staleAssignment }
        guard try !Self.hasOpenedDisruption(scope, on: connection) else { throw ClusterAssignmentStateError.invalidAuthority }
        let latest = try connection.query(
            """
            SELECT id, operation_id, project_id, group_kind, planned_action_type, status, plan_hash, checkpoint,
                fencing_token, intent_json_redacted, verification_json_redacted
            FROM operation_groups WHERE group_idempotency_key = ?
            ORDER BY updated_at DESC, created_at DESC, rowid DESC LIMIT 1
            """,
            bindings: [.text(binding.nodePlanSHA256)]
        )
        guard latest == [[group.id, group.operationID, projectID, group.groupKind, group.plannedActionType,
                          group.status.rawValue, group.planHash, group.checkpoint, group.fencingToken,
                          group.intentJSONRedacted, group.verificationJSONRedacted]] else {
            throw ClusterAssignmentStateError.staleAssignment
        }
    }

    private static func hasOpenedDisruption(_ scope: Scope, on connection: SQLiteConnection) throws -> Bool {
        guard let placement = scope.owner.clusterPlacement else { throw ClusterAssignmentStateError.staleAssignment }
        for assignment in scope.lineage {
            let opened = try connection.query("""
                SELECT 1 FROM cluster_worker_disruption_receipts
                WHERE assignment_uuid = ? AND placement_id = ? AND previous_resource_uuid = ? AND opened_at_ms IS NOT NULL
                LIMIT 1
                """, bindings: [
                    .text(assignment.binding.assignmentUUID.uuidString.lowercased()),
                    .text(placement.placementID.uuidString.lowercased()), .text(scope.owner.resourceUUID),
                ])
            if !opened.isEmpty { return true }
        }
        return false
    }

    private func permissionBindings(_ scope: Scope) -> [SQLiteValue] {
        [.text(scope.assignment.binding.assignmentUUID.uuidString.lowercased()), .text(scope.owner.resourceUUID)]
    }

    private static func attemptExists(_ operationID: String, on connection: SQLiteConnection) throws -> Bool {
        try connection.query(
            "SELECT 1 FROM restart_attempt_history WHERE id = ? AND operation_id = ? AND admitted = 1",
            bindings: [.text(operationID), .text(operationID)]
        ) == [["1"]]
    }
}
