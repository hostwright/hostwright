import Foundation
import HostwrightObservability

extension ClusterInitialUpJournal {
    package struct ScaleDown: Equatable, Sendable {
        package let entry: Entry
        package let previousOperation: UUID
        package let operatorGeneration: Int

        package var completed: Bool { entry.outcomes.values.allSatisfy { $0.status == .executed } }
    }

    struct ScaleDownScope: Codable, Equatable {
        let previousOperation: UUID
        let operatorGeneration: Int
    }

    package func reserveScaleDown(
        operation: UUID, previous: Entry, planSHA256: String, inputs: ClusterAssignmentRecoveryInputs,
        options: Options, assignments: [UUID: ClusterAssignmentBinding], authority: ClusterWorkerRemovalAuthority,
        operatorGeneration: Int
    ) throws -> ScaleDown {
        let project = previous.projectUUID
        let nodes = Set(previous.assignments.keys)
        let prior = try Self.scaleDownPlacement(previous.inputs, project: project)
        let retained = try Self.scaleDownPlacement(inputs, project: project)
        let retainedNodes = Set(retained.map(\.nodeUUID))
        guard operation != previous.operationUUID, planSHA256.wholeMatch(of: /[0-9a-f]{64}/) != nil,
              operatorGeneration > 0, options.matches(authority), previous.options.matches(authority),
              previous.outcomes.values.allSatisfy({ $0.status == .executed }), options.subject == previous.options.subject,
              options.runtimeProvider == previous.options.runtimeProvider,
              (options.controlManifestPath != nil) == retainedNodes.contains(authority.controlNodeUUID),
              inputs.manifestSHA256 != previous.inputs.manifestSHA256, retained.isStrictSubset(of: prior),
              nodes == Set(prior.map(\.nodeUUID)), nodes == Set(assignments.keys) else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        for (node, binding) in assignments {
            try inputs.requireMatching(binding)
            guard let predecessor = previous.assignments[node], binding.projectUUID == project,
                  binding.generation > predecessor.generation, binding.assignmentUUID != predecessor.assignmentUUID,
                  binding.fencingToken != predecessor.fencingToken else { throw ClusterAssignmentStateError.invalidBinding }
        }
        let scope = ScaleDownScope(previousOperation: previous.operationUUID, operatorGeneration: operatorGeneration)
        let outcomes = assignments.mapValues { _ in Outcome(status: .pending) }
        let entry = Entry(operationUUID: operation, projectUUID: project, planSHA256: planSHA256, inputs: inputs,
                          options: options, assignments: assignments, outcomes: outcomes)
        return try store.withValidatedConnection { connection in
            try connection.transaction {
                try Self.requireAuthority(authority, on: connection)
                try Self.requireCurrentOperator(options.subject, generation: operatorGeneration, on: connection)
                if let saved = try Self.readScaleDown(project: project, confirmation: planSHA256, on: connection) {
                    guard saved.previousOperation == previous.operationUUID, saved.operatorGeneration == operatorGeneration,
                          saved.entry.operationUUID == operation, saved.entry.inputs == inputs, saved.entry.assignments == assignments,
                          saved.entry.options == options else {
                        throw ClusterAssignmentStateError.conflictingReplay
                    }
                    return saved
                }
                guard try Self.load(project: project, on: connection) == previous,
                      try !Self.hasTeardown(project: project, on: connection),
                      try !Self.hasUnsettledDisruptions(project: project, on: connection) else {
                    throw ClusterAssignmentStateError.staleAssignment
                }
                for (node, assignment) in assignments {
                    guard try Self.nextAssignmentGeneration(project: project, node: node, on: connection) == assignment.generation else {
                        throw ClusterAssignmentStateError.staleAssignment
                    }
                }
                try connection.run("""
                    INSERT INTO cluster_operation_groups (
                        cluster_operation_uuid, project_uuid, cluster_plan_sha256, direction, lifecycle_command,
                        canonical_manifest, placement_map_json, execution_options_json, node_outcomes_json
                    ) VALUES (?, ?, ?, 'start', 'up', ?, ?, json_set(?, '$.initialUpVersion', 0, '$.scaleDown', json(?)), ?)
                    """, bindings: [Self.key(operation), Self.key(project), .text(planSHA256), .text(inputs.canonicalManifest),
                                     .text(inputs.canonicalPlacementMapJSON), .text(try Self.encode(options)),
                                     .text(try Self.encode(scope)), .text(try Self.encodeOutcomes(outcomes))])
                let context = ClusterOperationContext(clusterOperationUUID: operation)
                let decision = try EventLedger.clusterRecord(.placementDecided, operation: context, nodeUUID: authority.controlNodeUUID)
                try EventLedger.insert(decision.redacted(), on: connection)
                for (node, assignment) in assignments.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
                    try Self.insertDrainAssignment(assignment, node: node, operation: operation, status: .pending, on: connection)
                    let planned = try EventLedger.clusterRecord(.assignmentPlanned, operation: context, nodeUUID: node)
                    try EventLedger.insert(planned.redacted(), on: connection)
                }
                return ScaleDown(entry: entry, previousOperation: previous.operationUUID, operatorGeneration: operatorGeneration)
            }
        }
    }

    package func loadScaleDown(project: UUID, confirmation: String, authority: ClusterWorkerRemovalAuthority) throws -> ScaleDown? {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try Self.requireAuthority(authority, on: connection)
                return try Self.readScaleDown(project: project, confirmation: confirmation, on: connection)
            }
        }
    }

    package func stageControlScaleDownIntent(
        _ intent: OperationGroupRecord, binding: ClusterAssignmentBinding, operation: UUID, confirmation: String,
        predecessor: ClusterAssignmentBinding, manifestPath: String, authority: ClusterWorkerRemovalAuthority
    ) throws {
        try Self.validateControlIntent(intent, command: "stop", binding: binding, operation: operation)
        let project = binding.projectUUID
        let node = authority.controlNodeUUID
        try store.withValidatedConnection { connection in
            try connection.transaction {
                let (saved, _) = try Self.requirePendingControlScaleDown(binding, operation: operation, confirmation: confirmation,
                    predecessor: predecessor, manifestPath: manifestPath, authority: authority, on: connection)
                guard try connection.query("SELECT resource_uuid FROM projects WHERE id = ?", bindings: [.text(intent.projectID ?? "")])
                    == [[project.uuidString.lowercased()]] else { throw ClusterAssignmentStateError.staleAssignment }
                try persistControlIntent(intent, binding: binding, operation: operation, node: node, on: connection,
                    requireExisting: saved.entry.outcomes[node]?.status == .executed)
            }
        }
    }

    package func requireControlScaleDown(
        binding: ClusterAssignmentBinding, operation: UUID, confirmation: String, predecessor: ClusterAssignmentBinding,
        manifestPath: String, authority: ClusterWorkerRemovalAuthority
    ) throws -> ClusterAcceptedAssignment {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                let (saved, _) = try Self.requirePendingControlScaleDown(binding, operation: operation, confirmation: confirmation,
                    predecessor: predecessor, manifestPath: manifestPath, authority: authority, on: connection)
                return .init(binding: binding, inputs: saved.entry.inputs, nodeUUID: authority.controlNodeUUID,
                    controlNodeUUID: authority.controlNodeUUID, clusterOperationUUID: operation)
            }
        }
    }

    package func retireControlScaleDownOwnership(
        _ owner: OwnershipRecord, assignment: ClusterAcceptedAssignment, confirmation: String, predecessor: ClusterAssignmentBinding,
        manifestPath: String, group: String, leaseOwner: String, authority: ClusterWorkerRemovalAuthority
    ) throws {
        let binding = assignment.binding
        let project = binding.projectUUID
        let node = authority.controlNodeUUID
        guard assignment.nodeUUID == node, assignment.controlNodeUUID == node, let placement = owner.clusterPlacement,
              placement.nodeUUID == node, owner.projectResourceUUID == project.uuidString.lowercased() else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        try store.withValidatedConnection { connection in
            try connection.transaction {
                let (saved, previous) = try Self.requirePendingControlScaleDown(binding, operation: assignment.clusterOperationUUID,
                    confirmation: confirmation, predecessor: predecessor, manifestPath: manifestPath, authority: authority, on: connection)
                let retired = try Self.scaleDownPlacement(previous.inputs, project: project)
                    .subtracting(Self.scaleDownPlacement(saved.entry.inputs, project: project))
                guard assignment.inputs == saved.entry.inputs, saved.entry.outcomes[node]?.status == .pending,
                      retired.contains(where: {
                          $0.nodeUUID == node && $0.serviceName == owner.serviceName && $0.epoch == placement.epoch &&
                              ClusterOwnershipPlacement.identifier(projectUUID: project, service: $0.serviceName, replicaIndex: $0.replicaIndex,
                                  nodeUUID: node, epoch: $0.epoch) == placement.placementID.uuidString.lowercased()
                      }), try connection.query("""
                          SELECT 1 FROM operation_groups WHERE id = ? AND operation_id = ? AND plan_hash = ?
                              AND fencing_token = ? AND group_kind = 'lifecycle-v1' AND planned_action_type = 'stop'
                              AND status = 'active' AND checkpoint = 'finalizer:started' AND lock_owner = ? AND lock_expires_at > ?
                          """, bindings: [.text(group), Self.key(assignment.clusterOperationUUID), .text(binding.nodePlanSHA256),
                                           Self.key(binding.fencingToken), .text(leaseOwner),
                                           .text(ISO8601DateFormatter().string(from: Date()))]) == [["1"]],
                      try ClusterOwnershipPlacement.containers(projectUUID: project, nodeUUID: node, on: connection).contains(owner) else {
                    throw ClusterAssignmentStateError.staleAssignment
                }
                try connection.run("""
                    DELETE FROM ownership_records
                    WHERE id = ? AND resource_uuid = ? AND fencing_token = ? AND node_uuid = ? AND placement_id = ? AND placement_epoch = ?
                    """, bindings: [.text(owner.id), .text(owner.resourceUUID), .text(owner.fencingToken),
                                     Self.key(node), Self.key(placement.placementID), .int64(placement.epoch)])
                guard try connection.query("SELECT changes()") == [["1"]] else { throw ClusterAssignmentStateError.staleAssignment }
            }
        }
    }

    private static func requirePendingControlScaleDown(
        _ binding: ClusterAssignmentBinding, operation: UUID, confirmation: String, predecessor: ClusterAssignmentBinding,
        manifestPath: String, authority: ClusterWorkerRemovalAuthority, on connection: SQLiteConnection
    ) throws -> (ScaleDown, Entry) {
        try requireAuthority(authority, on: connection)
        let project = binding.projectUUID
        let node = authority.controlNodeUUID
        guard let saved = try readScaleDown(project: project, confirmation: confirmation, on: connection),
              saved.entry.operationUUID == operation, saved.entry.assignments[node] == binding,
              saved.entry.options.matches(authority), saved.entry.options.sourceManifestPath == manifestPath,
              let previous = try load(project: project, on: connection),
              previous.operationUUID == saved.previousOperation, previous.assignments[node] == predecessor,
              try !hasTeardown(project: project, on: connection) else { throw ClusterAssignmentStateError.staleAssignment }
        try requireCurrentOperator(saved.entry.options.subject, generation: saved.operatorGeneration, on: connection)
        return (saved, previous)
    }

    package func recordScaleDownReceipt(
        project: UUID, confirmation: String, operation: UUID, node: UUID, binding: ClusterAssignmentBinding, leaf: String?,
        authority: ClusterWorkerRemovalAuthority, now: Date = Date(), latencyMilliseconds: UInt64? = nil
    ) throws -> ScaleDown {
        guard (node == authority.controlNodeUUID) == (leaf == nil), let timestamp = ClusterNodeRepository.milliseconds(now) else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        return try store.withValidatedConnection { connection in
            try connection.transaction {
                try Self.requireAuthority(authority, on: connection)
                guard let saved = try Self.readScaleDown(project: project, confirmation: confirmation, on: connection),
                      saved.entry.operationUUID == operation, saved.entry.assignments[node] == binding,
                      saved.entry.options.matches(authority) else { throw ClusterAssignmentStateError.staleAssignment }
                try Self.requireCurrentOperator(saved.entry.options.subject, generation: saved.operatorGeneration, on: connection)
                if let leaf {
                    try ClusterWorkerRemovalRepository.requireActiveWorker(node, authority: authority, presentedLeaf: .server(leaf),
                                                                           nowMilliseconds: timestamp, on: connection)
                } else {
                    try Self.requireVerifiedControlSaga("stop", operation: operation, project: project, node: node, on: connection)
                }
                if saved.entry.outcomes[node]?.status == .executed { return saved }
                guard try Self.load(project: project, on: connection)?.operationUUID == saved.previousOperation,
                      try !Self.hasTeardown(project: project, on: connection) else { throw ClusterAssignmentStateError.staleAssignment }
                var outcomes = saved.entry.outcomes
                outcomes[node] = Outcome(status: .executed)
                try connection.run("UPDATE cluster_assignments SET state = 'executed' WHERE assignment_uuid = ? AND state = 'pending'",
                                   bindings: [Self.key(binding.assignmentUUID)])
                guard try connection.query("SELECT changes()") == [["1"]] else { throw ClusterAssignmentStateError.staleAssignment }
                try EventLedger.insertAssignmentCompletion(operation: operation, node: node, timestamp: now,
                                                           latencyMilliseconds: latencyMilliseconds, on: connection)
                try connection.run("UPDATE cluster_operation_groups SET node_outcomes_json = ? WHERE cluster_operation_uuid = ?",
                                   bindings: [.text(try Self.encodeOutcomes(outcomes)), Self.key(operation)])
                if outcomes.values.allSatisfy({ $0.status == .executed }) {
                    try connection.run("""
                        UPDATE cluster_operation_groups SET execution_options_json = json_set(execution_options_json, '$.initialUpVersion',
                            CASE cluster_operation_uuid WHEN ? THEN 1 ELSE 2 END)
                        WHERE cluster_operation_uuid IN (?, ?)
                        """, bindings: [Self.key(operation), Self.key(operation), Self.key(saved.previousOperation)])
                }
                guard let result = try Self.readScaleDown(project: project, confirmation: confirmation, on: connection) else {
                    throw ClusterAssignmentStateError.staleAssignment
                }
                return result
            }
        }
    }

    package func verifiedControlScaleDownOwnershipSource(
        binding: ClusterAssignmentBinding, operation: UUID, authority: ClusterWorkerRemovalAuthority
    ) throws -> ClusterAcceptedAssignment {
        let project = binding.projectUUID
        let node = authority.controlNodeUUID
        return try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try Self.requireAuthority(authority, on: connection)
                guard var entry = try Self.load(project: project, on: connection), entry.operationUUID == operation,
                      entry.assignments[node] == binding, entry.options.matches(authority),
                      entry.outcomes.values.allSatisfy({ $0.status == .executed }),
                      try !Self.hasTeardown(project: project, on: connection) else {
                    throw ClusterAssignmentStateError.staleAssignment
                }
                var source = binding
                while let scaleDown = try Self.readScaleDown(project: project, confirmation: entry.planSHA256, on: connection) {
                    guard scaleDown.completed, scaleDown.entry.operationUUID == entry.operationUUID,
                          scaleDown.entry.assignments[node] == source else {
                        throw ClusterAssignmentStateError.staleAssignment
                    }
                    try Self.requireVerifiedControlSaga("stop", operation: entry.operationUUID, project: project, node: node, on: connection)
                    let rows = try connection.query("""
                        SELECT cluster_operation_uuid, cluster_plan_sha256, canonical_manifest, placement_map_json,
                            json_set(execution_options_json, '$.initialUpVersion', 1), node_outcomes_json
                        FROM cluster_operation_groups
                        WHERE project_uuid = ? AND cluster_operation_uuid = ? AND direction = 'start' AND lifecycle_command = 'up'
                            AND json_extract(execution_options_json, '$.initialUpVersion') = 2
                        """, bindings: [Self.key(project), Self.key(scaleDown.previousOperation)])
                    guard rows.count == 1, let row = rows.first else { throw ClusterAssignmentStateError.staleAssignment }
                    let prior = try Self.readUpEntry(project: project, row: row, on: connection)
                    guard let predecessor = prior.assignments[node], predecessor.generation < source.generation,
                          predecessor.fencingToken != source.fencingToken, prior.options.matches(authority),
                          prior.outcomes.values.allSatisfy({ $0.status == .executed }),
                          try Self.scaleDownPlacement(entry.inputs, project: project)
                              .isStrictSubset(of: Self.scaleDownPlacement(prior.inputs, project: project)) else {
                        throw ClusterAssignmentStateError.staleAssignment
                    }
                    entry = prior
                    source = predecessor
                }
                try Self.requireVerifiedControlSaga("up", operation: entry.operationUUID, project: project, node: node, on: connection)
                return ClusterAcceptedAssignment(binding: source, inputs: entry.inputs, nodeUUID: node, controlNodeUUID: node,
                    clusterOperationUUID: entry.operationUUID)
            }
        }
    }

    static func hasPendingScaleDown(project: UUID, on connection: SQLiteConnection) throws -> Bool {
        try !connection.query("""
            SELECT 1 FROM cluster_operation_groups WHERE project_uuid = ? AND direction = 'start' AND lifecycle_command = 'up'
                AND json_type(execution_options_json, '$.scaleDown') = 'object'
                AND json_extract(execution_options_json, '$.initialUpVersion') = 0 LIMIT 1
            """, bindings: [key(project)]).isEmpty
    }

    private static func readScaleDown(project: UUID, confirmation: String, on connection: SQLiteConnection) throws -> ScaleDown? {
        let rows = try connection.query("""
            SELECT cluster_operation_uuid, cluster_plan_sha256, canonical_manifest, placement_map_json,
                json_set(execution_options_json, '$.initialUpVersion', 1), node_outcomes_json,
                json_extract(execution_options_json, '$.scaleDown'), json_extract(execution_options_json, '$.initialUpVersion')
            FROM cluster_operation_groups WHERE project_uuid = ? AND cluster_plan_sha256 = ?
                AND direction = 'start' AND lifecycle_command = 'up' AND json_type(execution_options_json, '$.scaleDown') = 'object'
            LIMIT 2
            """, bindings: [key(project), .text(confirmation)])
        guard let row = rows.first else { return nil }
        guard rows.count == 1, let encoded = row[6], let version = row[7].flatMap(Int.init) else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        let scope = try JSONDecoder().decode(ScaleDownScope.self, from: Data(encoded.utf8))
        let entry = try readUpEntry(project: project, row: row, on: connection)
        let completed = entry.outcomes.values.allSatisfy { $0.status == .executed }
        guard scope.operatorGeneration > 0, scope.previousOperation != entry.operationUUID,
              completed ? [1, 2].contains(version) : version == 0 else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        return ScaleDown(entry: entry, previousOperation: scope.previousOperation, operatorGeneration: scope.operatorGeneration)
    }

    static func scaleDownPlacementNodes(_ inputs: ClusterAssignmentRecoveryInputs, project: UUID) throws -> Set<UUID> {
        Set(try scaleDownPlacement(inputs, project: project).map(\.nodeUUID))
    }

    private static func scaleDownPlacement(_ inputs: ClusterAssignmentRecoveryInputs, project: UUID) throws -> Set<StoredPlacementMap.Replica> {
        let placement = try JSONDecoder().decode(StoredPlacementMap.self, from: Data(inputs.canonicalPlacementMapJSON.utf8))
        let replicas = Set(placement.replicas)
        let slots = Set(placement.replicas.map { "\($0.serviceName):\($0.replicaIndex)" })
        guard placement.projectUUID == project, !replicas.isEmpty, slots.count == placement.replicas.count else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        return replicas
    }
}
