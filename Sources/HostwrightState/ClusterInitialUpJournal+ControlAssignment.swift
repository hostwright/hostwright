import Foundation

extension ClusterInitialUpJournal {
    package func requireControlRolloutPredecessor(
        binding: ClusterAssignmentBinding, observation: ClusterDependencyFact, authority: ClusterWorkerRemovalAuthority
    ) throws -> ClusterAcceptedAssignment {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                let operation = observation.clusterOperationUUID
                let assignment = try Self.requireControlAssignment(binding, operation: operation, authority: authority,
                    manifestPath: nil, on: connection)
                let persisted = try ClusterDependencyFactRepository(store: store).load(
                    target: observation.target, operation: operation, on: connection)
                guard observation.target.nodeUUID == assignment.nodeUUID, let entry = try Self.load(project: binding.projectUUID, on: connection),
                      entry.operationUUID == operation, entry.outcomes.values.allSatisfy({ $0.status == .executed }),
                      try Self.loadReplacement(project: binding.projectUUID, authority: authority, on: connection) == nil,
                      persisted?.fact == observation else { throw ClusterDisruptionPermitError.invalidObservation }
                return assignment
            }
        }
    }

    package func requireControlAssignment(
        binding: ClusterAssignmentBinding, operation: UUID, authority: ClusterWorkerRemovalAuthority, manifestPath: String? = nil,
        forRolloutBudget: Bool = false
    ) throws -> ClusterAcceptedAssignment {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try Self.requireControlAssignment(binding, operation: operation, authority: authority, manifestPath: manifestPath,
                    forRolloutBudget: forRolloutBudget, on: connection)
            }
        }
    }

    static func requireControlAssignment(
        _ binding: ClusterAssignmentBinding, operation: UUID, authority: ClusterWorkerRemovalAuthority,
        manifestPath: String?, forRolloutBudget: Bool = false, observing: UUID? = nil, on connection: SQLiteConnection
    ) throws -> ClusterAcceptedAssignment {
        try requireAuthority(authority, on: connection)
        let node = authority.controlNodeUUID
        let replacement = try loadReplacement(project: binding.projectUUID, authority: authority, on: connection)
        if !forRolloutBudget, let replacement,
           replacement.reservation.destinationOperation == operation,
           let path = replacement.reservation.controlManifestPath, manifestPath.map({ $0 == path }) ?? true,
           replacement.reservation.destinations.contains(where: { $0.node == node && $0.binding == binding && $0.serverSHA256 == nil }) {
            return ClusterAcceptedAssignment(binding: binding, inputs: replacement.inputs, nodeUUID: node,
                controlNodeUUID: node, clusterOperationUUID: operation)
        }
        if !forRolloutBudget,
           let confirmation = try connection.query("""
               SELECT json_extract(reservation_json, '$.confirmation') FROM cluster_superseded_stops
               WHERE project_uuid = ? AND operation_uuid = ? AND state = 'completed'
               """, bindings: [key(binding.projectUUID), key(operation)]).first?.first ?? nil,
           let drain = try Self.drain(confirmation: confirmation, project: binding.projectUUID, authority: authority, on: connection),
           let path = drain.reservation.controlManifestPath, manifestPath.map({ $0 == path }) ?? true,
           drain.sourceStopped, drain.peersVerified.count == drain.reservation.peers.count,
           drain.reservation.destinations.contains(where: { $0.node == node && $0.binding == binding && $0.serverSHA256 == nil }),
           let previous = try load(project: binding.projectUUID, on: connection),
           previous.operationUUID == drain.reservation.previousOperation, previous.options.matches(authority),
           try !hasTeardown(project: binding.projectUUID, on: connection) {
            return ClusterAcceptedAssignment(binding: binding, inputs: drain.inputs, nodeUUID: node,
                                             controlNodeUUID: node, clusterOperationUUID: operation)
        }
        guard let saved = try load(project: binding.projectUUID, on: connection),
              saved.options.matches(authority), saved.operationUUID == operation, saved.assignments[node] == binding,
              let savedPath = saved.options.controlManifestPath, manifestPath.map({ $0 == savedPath }) ?? true,
              try !hasTeardown(project: binding.projectUUID, on: connection) else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        if forRolloutBudget {
            guard replacement == nil, saved.outcomes.values.allSatisfy({ $0.status == .executed }),
                  try !hasUnfinishedDrain(project: binding.projectUUID, on: connection) else {
                throw ClusterAssignmentStateError.staleAssignment
            }
            try ClusterDisruptionPermitRepository.requireControlBudgetPeer(saved, observing: observing, on: connection)
        } else if try hasUnsettledDisruptions(project: binding.projectUUID, on: connection) {
            throw ClusterAssignmentStateError.staleAssignment
        }
        return ClusterAcceptedAssignment(binding: binding, inputs: saved.inputs, nodeUUID: node,
                                         controlNodeUUID: node, clusterOperationUUID: operation)
    }
}
