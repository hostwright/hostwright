import Foundation

extension ClusterInitialUpJournal {
    package func requireControlTeardownSource(
        binding: ClusterAssignmentBinding, operation: UUID, predecessor: ClusterAssignmentBinding, previousOperation: UUID,
        placements: Set<UUID>, schedule: ClusterDownReplicaSchedule, authority: ClusterWorkerRemovalAuthority, kind: TeardownKind = .down
    ) throws -> ClusterAcceptedAssignment {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try Self.requireControlTeardownSource(binding, operation: operation, predecessor: predecessor, previousOperation: previousOperation,
                    placements: placements, schedule: schedule, authority: authority, kind: kind, on: connection)
            }
        }
    }

    static func requireControlTeardownSource(
        _ binding: ClusterAssignmentBinding, operation: UUID, predecessor: ClusterAssignmentBinding, previousOperation: UUID,
        placements: Set<UUID>, schedule: ClusterDownReplicaSchedule, authority: ClusterWorkerRemovalAuthority,
        kind: TeardownKind = .down, on connection: SQLiteConnection
    ) throws -> ClusterAcceptedAssignment {
        try requireAuthority(authority, on: connection)
        let node = authority.controlNodeUUID
        guard !placements.isEmpty, let tail = try lifecycleTail(project: binding.projectUUID, authority: authority, on: connection),
              tail.start == nil, case let previous = tail.running, previous.options.matches(authority),
              previous.operationUUID == previousOperation, previous.assignments[node] == predecessor,
              let saved = try loadTeardown(previous, schedule: schedule, authority: authority, kind: kind, on: connection),
              saved.entry.operationUUID == operation, saved.entry.assignments[node] == binding,
              saved.entry.options.controlManifestPath != nil else { throw ClusterAssignmentStateError.staleAssignment }
        let verifiedWaveCount = saved.nextWave + (saved.verifiedNodesInWave.contains(node) ? 1 : 0)
        let verified = Set(schedule.waves.prefix(verifiedWaveCount).joined().filter { $0.nodeUUID == node }.map(\.placementID))
        guard placements.isSubset(of: verified) else { throw ClusterAssignmentStateError.staleAssignment }
        return ClusterAcceptedAssignment(binding: binding, inputs: saved.entry.inputs, nodeUUID: node,
                                         controlNodeUUID: node, clusterOperationUUID: operation)
    }

    package func requireControlTeardownAssignment(
        binding: ClusterAssignmentBinding, operation: UUID, predecessor: ClusterAssignmentBinding,
        previousOperation: UUID, wave: Int, schedule: ClusterDownReplicaSchedule, manifestPath: String,
        authority: ClusterWorkerRemovalAuthority, operatorGeneration: Int? = nil, kind: TeardownKind = .down
    ) throws -> ClusterAcceptedAssignment {
        let node = authority.controlNodeUUID
        guard schedule.waves.indices.contains(wave), schedule.waves[wave].contains(where: { $0.nodeUUID == node }) else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        return try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try Self.requireAuthority(authority, on: connection)
                guard let tail = try Self.lifecycleTail(project: binding.projectUUID, authority: authority, on: connection),
                      tail.start == nil, case let previous = tail.running, previous.options.matches(authority),
                      previous.operationUUID == previousOperation, previous.assignments[node] == predecessor,
                      let saved = try Self.loadTeardown(previous, schedule: schedule, authority: authority, kind: kind, on: connection),
                      saved.entry.operationUUID == operation, saved.entry.assignments[node] == binding,
                      saved.entry.options.controlManifestPath == manifestPath,
                      saved.nextWave == wave, !saved.verifiedNodesInWave.contains(node),
                      kind == .down || saved.operatorGeneration == operatorGeneration else {
                    throw ClusterAssignmentStateError.staleAssignment
                }
                try Self.requireCurrentOperator(saved.entry.options.subject, generation: operatorGeneration, on: connection)
                let intents = try connection.query("""
                    SELECT 1 FROM operation_groups
                    WHERE group_kind = 'lifecycle-v1' AND planned_action_type = ? AND group_idempotency_key = ?
                        AND plan_hash = ? AND operation_id = ? AND fencing_token = ? LIMIT 2
                    """, bindings: [.text(kind.rawValue), .text(binding.nodePlanSHA256), .text(binding.nodePlanSHA256), Self.key(operation), Self.key(binding.fencingToken)])
                guard intents == [["1"]] else { throw ClusterAssignmentStateError.staleAssignment }
                return ClusterAcceptedAssignment(binding: binding, inputs: saved.entry.inputs, nodeUUID: node,
                                                 controlNodeUUID: node, clusterOperationUUID: operation)
            }
        }
    }

    package func recordVerifiedControlTeardownReceipt(
        binding: ClusterAssignmentBinding, operation: UUID, predecessor: ClusterAssignmentBinding, previousOperation: UUID,
        wave: Int, placements: Set<UUID>, schedule: ClusterDownReplicaSchedule, manifestPath: String,
        authority: ClusterWorkerRemovalAuthority, operatorGeneration: Int?, latencyMilliseconds: UInt64?, kind: TeardownKind = .down
    ) throws -> Teardown {
        try recordTeardownReceipt(operation: operation, wave: wave, node: authority.controlNodeUUID, binding: binding, placements: placements,
            source: .control(predecessor: predecessor, previousOperation: previousOperation, manifestPath: manifestPath),
            schedule: schedule, authority: authority, operatorGeneration: operatorGeneration, latencyMilliseconds: latencyMilliseconds, kind: kind)
    }
}
