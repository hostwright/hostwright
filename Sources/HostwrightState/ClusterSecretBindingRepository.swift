import Foundation
import HostwrightCore
import HostwrightObservability

package enum ClusterSecretBindingPhase: String, Equatable, Sendable {
    case reserved, installed, revoking, revoked
}

package struct ClusterSecretBindingRepository: Sendable {
    private let store: SQLiteStateStore

    package init(store: SQLiteStateStore) { self.store = store }

    package func protectsRuntimeLogs(projectID: String, service: String) throws -> Bool {
        let standardID = HostwrightResourceUUID.legacy(kind: "project", identifier: projectID)
        return try store.withValidatedConnection(readOnly: true) { connection in
            try !connection.query("""
                SELECT 1 FROM cluster_secret_bindings AS binding
                JOIN cluster_accepted_assignments AS accepted USING (assignment_uuid)
                WHERE binding.service_name = ? AND (
                    accepted.project_uuid = ? OR accepted.project_uuid = (SELECT resource_uuid FROM projects WHERE id = ?)
                ) AND (
                    binding.phase != 'revoked' OR EXISTS (
                        SELECT 1 FROM ownership_records AS owner
                        WHERE owner.project_resource_uuid = accepted.project_uuid
                          AND owner.resource_uuid = binding.workload_uuid AND owner.resource_generation = binding.generation
                    )
                )
                LIMIT 1
                """, bindings: [.text(service), .text(standardID), .text(projectID)]).isEmpty
        }
    }

    package func reserve(
        _ scope: ClusterSecretBindingScope, for assignment: ClusterAcceptedAssignment,
        authority: ClusterWorkerAssignmentAuthority, requireLiveSession: () throws -> Void
    ) throws -> ClusterSecretBindingPhase {
        try require(scope, for: assignment, authority: authority)
        return try store.withValidatedConnection { connection in
            try connection.transaction {
                try assignment.requireCurrent(on: connection)
                try authority.sessionMode.require(.secret)
                try authority.require(on: connection)
                try requireLiveSession()
                if let previous = try phase(scope, on: connection) {
                    guard previous == .reserved || previous == .installed else { throw ClusterSecretBindingError.revoked }
                    return previous
                }
                try connection.run(
                    """
                    INSERT INTO cluster_secret_bindings (assignment_uuid, workload_uuid, generation, name, service_name, binding_uuid, phase)
                    VALUES (?, ?, ?, ?, ?, ?, 'reserved')
                    """,
                    bindings: key(scope) + [.text(scope.serviceName), .text(scope.bindingUUID.uuidString.lowercased())]
                )
                try requireLiveSession()
                return .reserved
            }
        }
    }

    package func markInstalled(
        _ scope: ClusterSecretBindingScope, for assignment: ClusterAcceptedAssignment,
        authority: ClusterWorkerAssignmentAuthority, requireLiveSession: () throws -> Void
    ) throws {
        try require(scope, for: assignment, authority: authority)
        try store.withValidatedConnection { connection in
            try connection.transaction {
                try assignment.requireCurrent(on: connection)
                try authority.sessionMode.require(.secret)
                try authority.require(on: connection)
                try requireLiveSession()
                guard let previous = try phase(scope, on: connection) else { throw ClusterSecretBindingError.missing }
                if previous == .installed { return }
                guard previous == .reserved else { throw ClusterSecretBindingError.revoked }
                try connection.run(
                    """
                    UPDATE cluster_secret_bindings SET phase = 'installed'
                    WHERE assignment_uuid = ? AND workload_uuid = ? AND generation = ? AND name = ? AND phase = 'reserved'
                    """, bindings: key(scope)
                )
                let event = try EventLedger.clusterRecord(
                    .secretDelivered, operation: ClusterOperationContext(clusterOperationUUID: assignment.clusterOperationUUID),
                    nodeUUID: scope.nodeUUID, name: scope.name
                )
                try EventLedger.insert(event.redacted(), on: connection)
                try requireLiveSession()
            }
        }
    }

    package func phase(_ scope: ClusterSecretBindingScope, for assignment: ClusterAcceptedAssignment) throws -> ClusterSecretBindingPhase? {
        try require(scope, for: assignment)
        return try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try assignment.requireCurrent(on: connection)
                return try phase(scope, on: connection)
            }
        }
    }

    package func revokeEndedGeneration(
        workload: UUID, generation: Int, service: String, for assignment: ClusterAcceptedAssignment,
        historicalAssignment: UUID? = nil, requireAuthority: () throws -> Void, remove: (UUID) throws -> Void
    ) throws {
        guard generation > 0, service.wholeMatch(of: /[a-z0-9][a-z0-9-]{0,62}/) != nil else {
            throw ClusterSecretBindingError.invalidScope
        }
        func validateAuthority() throws {
            try Task.checkCancellation()
            try requireAuthority()
        }
        try StateUpgradeService(store: store).withSerializedLifecycleMutation {
            while true {
                try validateAuthority()
                guard let pending = try beginRevocation(workload: workload, generation: generation, service: service, for: assignment,
                                                        historicalAssignment: historicalAssignment) else {
                    return
                }
                try validateAuthority()
                try remove(pending.bindingUUID)
                try validateAuthority()
                try store.withValidatedConnection { connection in
                    try connection.transaction {
                        try assignment.requireCurrent(on: connection)
                        guard try phase(pending, on: connection) == .revoking else { throw ClusterSecretBindingError.bindingMismatch }
                        try connection.run("""
                            UPDATE cluster_secret_bindings SET phase = 'revoked'
                            WHERE binding_uuid = ? AND phase = 'revoking'
                            """, bindings: [.text(pending.bindingUUID.uuidString.lowercased())])
                        let event = try EventLedger.clusterRecord(
                            .secretRevoked, operation: ClusterOperationContext(clusterOperationUUID: assignment.clusterOperationUUID),
                            nodeUUID: assignment.nodeUUID, name: pending.name
                        )
                        try EventLedger.insert(event.redacted(), on: connection)
                    }
                }
            }
        }
    }

    package func revokeCompletedTeardown(
        predecessor: ClusterAssignmentBinding, previousOperation: UUID, successor: ClusterAcceptedAssignment,
        authority: ClusterWorkerAssignmentAuthority, kind: ClusterInitialUpJournal.TeardownKind,
        requireLiveSession: () throws -> Void, remove: (UUID) throws -> Void
    ) throws {
        try requireLiveSession()
        let lineage = try ClusterWorkerAssignmentJournal(store: store).endedAssignmentLineage(
            predecessor, operationUUID: previousOperation, successor: successor, authority: authority, kind: kind)
        for assignment in lineage {
            try revokeEndedAssignment(assignment, replacingWith: successor, requireAuthority: {
                try requireLiveSession()
                try authority.requireCurrent(store: store)
            }, remove: remove)
        }
    }

    package func revokeEndedAssignment(
        _ predecessor: ClusterAcceptedAssignment, replacingWith successor: ClusterAcceptedAssignment,
        requireAuthority: () throws -> Void, remove: (UUID) throws -> Void
    ) throws {
        guard predecessor.binding.projectUUID == successor.binding.projectUUID, predecessor.nodeUUID == successor.nodeUUID,
              predecessor.controlNodeUUID == successor.controlNodeUUID,
              predecessor.binding.generation < successor.binding.generation else {
            throw ClusterSecretBindingError.bindingMismatch
        }
        let previous = predecessor.binding.assignmentUUID
        let generations = try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try predecessor.requireStored(latest: false, on: connection)
                try successor.requireCurrent(on: connection)
                return try connection.query(
                    """
                    SELECT DISTINCT workload_uuid, generation, service_name FROM cluster_secret_bindings
                    WHERE assignment_uuid = ? AND phase != 'revoked' ORDER BY workload_uuid, generation, service_name
                    """,
                    bindings: [.text(previous.uuidString.lowercased())]
                )
            }
        }
        for row in generations {
            guard let workload = row[0].flatMap(UUID.init(uuidString:)), let generation = row[1].flatMap(Int.init),
                  let service = row[2] else { throw ClusterSecretBindingError.bindingMismatch }
            try revokeEndedGeneration(workload: workload, generation: generation, service: service, for: successor,
                                      historicalAssignment: previous, requireAuthority: requireAuthority, remove: remove)
        }
    }

    private func beginRevocation(
        workload: UUID, generation: Int, service: String, for assignment: ClusterAcceptedAssignment, historicalAssignment: UUID?
    ) throws -> ClusterSecretBindingScope? {
        try store.withValidatedConnection { connection in
            try connection.transaction {
                try assignment.requireCurrent(on: connection)
                let node = assignment.nodeUUID.uuidString.lowercased()
                guard let row = try connection.query("""
                    SELECT binding.assignment_uuid, binding.service_name, binding.name, binding.binding_uuid,
                           inputs.cluster_uuid, inputs.control_node_uuid, active.cluster_uuid
                    FROM cluster_secret_bindings AS binding
                    JOIN cluster_accepted_assignments AS history USING (assignment_uuid)
                    JOIN cluster_assignment_recovery_inputs AS active ON active.assignment_uuid = ?
                    JOIN cluster_assignment_recovery_inputs AS inputs ON inputs.assignment_uuid = binding.assignment_uuid
                    WHERE history.cluster_uuid = active.cluster_uuid AND history.project_uuid = ?
                      AND inputs.node_uuid = ?
                      AND binding.assignment_uuid = COALESCE(?, binding.assignment_uuid)
                      AND binding.workload_uuid = ? AND binding.generation = ? AND binding.phase != 'revoked'
                    ORDER BY binding.binding_uuid LIMIT 1
                    """, bindings: [
                        .text(assignment.binding.assignmentUUID.uuidString.lowercased()),
                        .text(assignment.binding.projectUUID.uuidString.lowercased()), .text(node),
                        historicalAssignment.map { .text($0.uuidString.lowercased()) } ?? .null,
                        .text(workload.uuidString.lowercased()), .int(generation),
                    ]).first else { return nil }
                guard let historicalAssignment = row[0].flatMap(UUID.init(uuidString:)), row[1] == service,
                      let name = row[2], row[4] == row[6], row[5] == assignment.controlNodeUUID.uuidString.lowercased() else {
                    throw ClusterSecretBindingError.bindingMismatch
                }
                let scope = try ClusterSecretBindingScope(
                    assignmentUUID: historicalAssignment, projectUUID: assignment.binding.projectUUID,
                    nodeUUID: assignment.nodeUUID, workloadUUID: workload, generation: generation, serviceName: service, name: name
                )
                guard row[3] == scope.bindingUUID.uuidString.lowercased() else { throw ClusterSecretBindingError.bindingMismatch }
                try connection.run("""
                    UPDATE cluster_secret_bindings SET phase = 'revoking' WHERE binding_uuid = ? AND phase != 'revoked'
                    """, bindings: [.text(scope.bindingUUID.uuidString.lowercased())])
                return scope
            }
        }
    }

    private func require(_ scope: ClusterSecretBindingScope, for assignment: ClusterAcceptedAssignment) throws {
        guard scope.assignmentUUID == assignment.binding.assignmentUUID, scope.projectUUID == assignment.binding.projectUUID,
              scope.nodeUUID == assignment.nodeUUID, scope.nodeUUID != assignment.controlNodeUUID else {
            throw ClusterSecretBindingError.bindingMismatch
        }
    }

    private func require(
        _ scope: ClusterSecretBindingScope, for assignment: ClusterAcceptedAssignment, authority: ClusterWorkerAssignmentAuthority
    ) throws {
        try require(scope, for: assignment)
        guard assignment.nodeUUID == authority.nodeUUID, assignment.controlNodeUUID == authority.controlNodeUUID else {
            throw ClusterSecretBindingError.bindingMismatch
        }
    }

    private func key(_ scope: ClusterSecretBindingScope) -> [SQLiteValue] {
        [.text(scope.assignmentUUID.uuidString.lowercased()), .text(scope.workloadUUID.uuidString.lowercased()),
         .int(scope.generation), .text(scope.name)]
    }

    private func phase(_ scope: ClusterSecretBindingScope, on connection: SQLiteConnection) throws -> ClusterSecretBindingPhase? {
        let rows = try connection.query(
            """
            SELECT service_name, binding_uuid, phase FROM cluster_secret_bindings
            WHERE assignment_uuid = ? AND workload_uuid = ? AND generation = ? AND name = ?
            """, bindings: key(scope)
        )
        guard let row = rows.first else { return nil }
        guard row[0] == scope.serviceName, row[1] == scope.bindingUUID.uuidString.lowercased(),
              let phase = row[2].flatMap(ClusterSecretBindingPhase.init(rawValue:)) else {
            throw ClusterSecretBindingError.bindingMismatch
        }
        return phase
    }
}
