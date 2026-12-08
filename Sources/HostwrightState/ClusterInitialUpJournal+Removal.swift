import Crypto
import Foundation
import HostwrightControlPlane

extension ClusterInitialUpJournal {
    package struct RemovalPlan: Codable, Equatable, Sendable {
        package struct Node: Codable, Equatable, Sendable {
            package let nodeUUID: UUID
            package let binding: ClusterAssignmentBinding
            package let serverSHA256: String?

            package init(nodeUUID: UUID, binding: ClusterAssignmentBinding, serverSHA256: String?) {
                self.nodeUUID = nodeUUID
                self.binding = binding
                self.serverSHA256 = serverSHA256
            }
        }

        package let projectUUID: UUID
        package let operationUUID: UUID
        package let downOperationUUID: UUID
        package let downPlanSHA256: String
        package let downScheduleSHA256: String
        package let options: Options
        package let operatorGeneration: Int
        package let nodes: [Node]
        package let purpose: Purpose?

        package enum Purpose: String, Codable, Sendable {
            case cleanup
        }

        package init(
            projectUUID: UUID, operationUUID: UUID, downOperationUUID: UUID, downPlanSHA256: String, downScheduleSHA256: String,
            options: Options, operatorGeneration: Int, nodes: [Node], purpose: Purpose? = nil
        ) {
            self.projectUUID = projectUUID
            self.operationUUID = operationUUID
            self.downOperationUUID = downOperationUUID
            self.downPlanSHA256 = downPlanSHA256
            self.downScheduleSHA256 = downScheduleSHA256
            self.options = options
            self.operatorGeneration = operatorGeneration
            self.purpose = purpose
            self.nodes = nodes.sorted { $0.nodeUUID.uuidString < $1.nodeUUID.uuidString }
        }

        package func sha256() throws -> String {
            let bytes = Data("hostwright.cluster.removal.v1\n".utf8) + (try ControlPlaneCanonicalJSON.encode(self))
            return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        }
    }

    package struct Removal: Equatable, Sendable {
        package let plan: RemovalPlan
        package let completedNodes: Set<UUID>
    }

    package func beginRemoval(
        _ plan: RemovalPlan, confirmation: String, schedule: ClusterDownReplicaSchedule, authority: ClusterWorkerRemovalAuthority,
        controlIntent: OperationGroupRecord? = nil
    ) throws -> Removal {
        guard try plan.sha256() == confirmation else { throw ClusterAssignmentStateError.invalidBinding }
        let control = authority.controlNodeUUID
        let controlBinding = plan.nodes.first(where: { $0.nodeUUID == control })?.binding
        guard (controlBinding != nil) == (controlIntent != nil) else { throw ClusterAssignmentStateError.invalidBinding }
        if let controlIntent, let controlBinding {
            try Self.validateControlIntent(controlIntent, command: "rm", binding: controlBinding, operation: plan.operationUUID)
        }
        return try store.withValidatedConnection { connection in
            try connection.transaction {
                let down = try Self.requireRemovalBase(plan, schedule: schedule, authority: authority, on: connection)
                guard try Self.readRestart(project: plan.projectUUID, on: connection) == nil else {
                    throw ClusterAssignmentStateError.conflictingReplay
                }
                try Self.requireCurrentOperator(plan.options.subject, generation: plan.operatorGeneration, on: connection)
                if let saved = try Self.loadRemoval(project: plan.projectUUID, on: connection) {
                    guard saved.plan == plan else { throw ClusterAssignmentStateError.conflictingReplay }
                    if let controlIntent, let controlBinding {
                        try persistControlIntent(controlIntent, binding: controlBinding, operation: plan.operationUUID,
                            node: control, on: connection, requireExisting: true)
                    }
                    return saved
                }
                for node in plan.nodes { try Self.requireRemovalWorker(node, authority: authority, on: connection) }
                try connection.run("""
                    INSERT INTO cluster_operation_groups (
                        cluster_operation_uuid, project_uuid, cluster_plan_sha256, direction, lifecycle_command,
                        canonical_manifest, placement_map_json, execution_options_json, node_outcomes_json
                    ) VALUES (?, ?, ?, 'teardown', 'rm', ?, ?, ?, ?)
                    """, bindings: [
                        Self.key(plan.operationUUID), Self.key(plan.projectUUID), .text(confirmation), .text(down.inputs.canonicalManifest),
                        .text(down.inputs.canonicalPlacementMapJSON), .text(try Self.encode(plan.options)), .text(try Self.encode(plan))
                    ])
                for node in plan.nodes {
                    let binding = node.binding
                    try connection.run("""
                        INSERT INTO cluster_assignments (
                            assignment_uuid, cluster_operation_uuid, project_uuid, node_uuid, generation, fencing_token,
                            slice_sha256, manifest_sha256, node_plan_sha256, state
                        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 'pending')
                        """, bindings: [
                            Self.key(binding.assignmentUUID), Self.key(plan.operationUUID), Self.key(plan.projectUUID), Self.key(node.nodeUUID),
                            .int64(binding.generation), Self.key(binding.fencingToken), .text(binding.placementMapSHA256),
                            .text(binding.manifestSHA256), .text(binding.nodePlanSHA256)
                        ])
                }
                if let controlIntent, let controlBinding {
                    try persistControlIntent(controlIntent, binding: controlBinding, operation: plan.operationUUID,
                                             node: control, on: connection)
                }
                return Removal(plan: plan, completedNodes: [])
            }
        }
    }

    package func loadRemoval(
        project: UUID, schedule: ClusterDownReplicaSchedule, authority: ClusterWorkerRemovalAuthority
    ) throws -> Removal? {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try Self.requireAuthority(authority, on: connection)
                guard let saved = try Self.loadRemoval(project: project, on: connection) else { return nil }
                _ = try Self.requireRemovalBase(saved.plan, schedule: schedule, authority: authority, on: connection)
                return saved
            }
        }
    }

    package func requireControlRemoval(
        _ plan: RemovalPlan, binding: ClusterAssignmentBinding, schedule: ClusterDownReplicaSchedule,
        authority: ClusterWorkerRemovalAuthority
    ) throws -> ClusterAcceptedAssignment {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try Self.requireControlRemoval(plan, binding: binding, schedule: schedule, authority: authority, on: connection)
            }
        }
    }

    static func requireControlRemoval(
        _ plan: RemovalPlan, binding: ClusterAssignmentBinding, schedule: ClusterDownReplicaSchedule,
        authority: ClusterWorkerRemovalAuthority, on connection: SQLiteConnection
    ) throws -> ClusterAcceptedAssignment {
        let down = try requireRemovalBase(plan, schedule: schedule, authority: authority, on: connection)
        try requireCurrentOperator(plan.options.subject, generation: plan.operatorGeneration, on: connection)
        let node = authority.controlNodeUUID
        guard let saved = try loadRemoval(project: plan.projectUUID, on: connection), saved.plan == plan,
              plan.nodes.first(where: { $0.nodeUUID == node })?.binding == binding,
              try controlRemovalIntent(binding, operation: plan.operationUUID, on: connection) == [["1"]] else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        return ClusterAcceptedAssignment(binding: binding, inputs: down.inputs, nodeUUID: node,
            controlNodeUUID: node, clusterOperationUUID: plan.operationUUID)
    }

    package func recordRemovalReceipt(
        _ plan: RemovalPlan, node: RemovalPlan.Node, schedule: ClusterDownReplicaSchedule,
        authority: ClusterWorkerRemovalAuthority, requiringWorkers: Set<UUID> = [], latencyMilliseconds: UInt64? = nil
    ) throws -> Removal {
        try store.withValidatedConnection { connection in
            try connection.transaction {
                _ = try Self.requireRemovalBase(plan, schedule: schedule, authority: authority, on: connection)
                try Self.requireCurrentOperator(plan.options.subject, generation: plan.operatorGeneration, on: connection)
                guard let saved = try Self.loadRemoval(project: plan.projectUUID, on: connection), saved.plan == plan,
                      saved.plan.nodes.contains(node) else { throw ClusterAssignmentStateError.staleAssignment }
                if node.nodeUUID == authority.controlNodeUUID {
                    guard try Self.controlRemovalIntent(node.binding, operation: plan.operationUUID, verified: true, on: connection) == [["1"]],
                          try connection.query("""
                            SELECT 1 FROM ownership_records
                            WHERE project_resource_uuid = ? AND node_uuid = ? AND resource_type = 'container' LIMIT 1
                            """, bindings: [Self.key(plan.projectUUID), Self.key(node.nodeUUID)]).isEmpty else {
                        throw ClusterAssignmentStateError.staleAssignment
                    }
                } else {
                    try Self.requireRemovalWorker(node, authority: authority, on: connection)
                }
                let workers = saved.plan.nodes.filter { requiringWorkers.contains($0.nodeUUID) && $0.serverSHA256 != nil }
                guard workers.count == requiringWorkers.count else { throw ClusterAssignmentStateError.invalidBinding }
                for worker in workers {
                    try Self.requireRemovalWorker(worker, authority: authority, on: connection)
                }
                guard !saved.completedNodes.contains(node.nodeUUID) else { return saved }
                try connection.run("""
                    UPDATE cluster_assignments SET state = 'executed'
                    WHERE cluster_operation_uuid = ? AND node_uuid = ? AND state = 'pending'
                    """, bindings: [Self.key(plan.operationUUID), Self.key(node.nodeUUID)])
                try EventLedger.insertAssignmentCompletion(operation: plan.operationUUID, node: node.nodeUUID, timestamp: Date(),
                    latencyMilliseconds: latencyMilliseconds, on: connection)
                return Removal(plan: saved.plan, completedNodes: saved.completedNodes.union([node.nodeUUID]))
            }
        }
    }

    private static func requireRemovalBase(
        _ plan: RemovalPlan, schedule: ClusterDownReplicaSchedule, authority: ClusterWorkerRemovalAuthority, on connection: SQLiteConnection
    ) throws -> Entry {
        try requireAuthority(authority, on: connection)
        guard plan.options.matches(authority), plan.options.recoveryAuthorization == nil, plan.options.delegatedImageTrust == nil,
              (1...300).contains(plan.options.timeoutSeconds), (1...32).contains(plan.options.parallelism), plan.operatorGeneration > 0,
              plan.operationUUID != plan.downOperationUUID, plan.downScheduleSHA256 == (try schedule.sha256()),
              let tail = try lifecycleTail(project: plan.projectUUID, authority: authority, on: connection),
              tail.start == nil, tail.kind == .down, case let previous = tail.running, previous.options.matches(authority),
              plan.operationUUID != previous.operationUUID,
              let down = try loadTeardown(previous, schedule: schedule, authority: authority, on: connection),
              down.nextWave == schedule.waves.count, down.entry.operationUUID == plan.downOperationUUID,
              down.entry.planSHA256 == plan.downPlanSHA256, plan.options.controlManifestPath == down.entry.options.controlManifestPath else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        guard plan.nodes.count == down.entry.assignments.count, Set(plan.nodes.map(\.nodeUUID)) == Set(down.entry.assignments.keys),
              plan.nodes == plan.nodes.sorted(by: { $0.nodeUUID.uuidString < $1.nodeUUID.uuidString }) else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        for node in plan.nodes {
            let binding = node.binding
            guard let predecessor = down.entry.assignments[node.nodeUUID], predecessor.generation < Int64.max,
                  binding.projectUUID == plan.projectUUID, binding.generation == predecessor.generation + 1,
                  binding.assignmentUUID != predecessor.assignmentUUID, binding.fencingToken != predecessor.fencingToken,
                  (node.serverSHA256 == nil) == (node.nodeUUID == authority.controlNodeUUID),
                  node.serverSHA256.map({ $0.wholeMatch(of: /[0-9a-f]{64}/) != nil }) ?? true else {
                throw ClusterAssignmentStateError.invalidBinding
            }
            try down.entry.inputs.requireMatching(binding)
        }
        return down.entry
    }

    private static func loadRemoval(project: UUID, on connection: SQLiteConnection) throws -> Removal? {
        let rows = try connection.query("""
            SELECT cluster_operation_uuid, cluster_plan_sha256, node_outcomes_json
            FROM cluster_operation_groups WHERE project_uuid = ? AND direction = 'teardown' AND lifecycle_command = 'rm'
            LIMIT 2
            """, bindings: [key(project)])
        guard let row = rows.first else { return nil }
        guard rows.count == 1, let payload = row[2] else { throw ClusterAssignmentStateError.invalidBinding }
        let plan = try JSONDecoder().decode(RemovalPlan.self, from: Data(payload.utf8))
        guard plan.projectUUID == project, plan.operationUUID.uuidString.lowercased() == row[0],
              try plan.sha256() == row[1] else { throw ClusterAssignmentStateError.invalidBinding }
        let storedNodes = try connection.query("""
            SELECT node_uuid, assignment_uuid, fencing_token, generation, manifest_sha256, slice_sha256, node_plan_sha256, state
            FROM cluster_assignments WHERE cluster_operation_uuid = ? AND project_uuid = ? ORDER BY node_uuid
            """, bindings: [key(plan.operationUUID), key(project)])
        guard storedNodes.count == plan.nodes.count else { throw ClusterAssignmentStateError.invalidBinding }
        var completed = Set<UUID>()
        for (node, stored) in zip(plan.nodes, storedNodes) {
            let binding = node.binding
            let expected = [node.nodeUUID.uuidString.lowercased(), binding.assignmentUUID.uuidString.lowercased(),
                            binding.fencingToken.uuidString.lowercased(), String(binding.generation),
                            binding.manifestSHA256, binding.placementMapSHA256, binding.nodePlanSHA256]
            guard Array(stored.prefix(7)) == expected.map(Optional.some), let state = stored[7],
                  state == "pending" || state == "executed" else { throw ClusterAssignmentStateError.invalidBinding }
            if state == "executed" { completed.insert(node.nodeUUID) }
        }
        return Removal(plan: plan, completedNodes: completed)
    }

    private static func requireRemovalWorker(
        _ node: RemovalPlan.Node, authority: ClusterWorkerRemovalAuthority, on connection: SQLiteConnection
    ) throws {
        guard node.nodeUUID != authority.controlNodeUUID else { return }
        guard let leaf = node.serverSHA256, let now = ClusterNodeRepository.milliseconds(Date()) else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        try ClusterWorkerRemovalRepository.requireActiveWorker(
            node.nodeUUID, authority: authority, presentedLeaf: .server(leaf), nowMilliseconds: now, on: connection
        )
    }

    private static func controlRemovalIntent(
        _ binding: ClusterAssignmentBinding, operation: UUID, verified: Bool = false, on connection: SQLiteConnection
    ) throws -> [[String?]] {
        try connection.query("""
            SELECT 1 FROM operation_groups
            WHERE operation_id = ? AND group_kind = 'lifecycle-v1' AND planned_action_type = 'rm'
                AND group_idempotency_key = ? AND plan_hash = ? AND fencing_token = ?
                AND (? = 0 OR (status = 'succeeded' AND checkpoint = 'verified' AND lock_owner IS NULL AND lock_expires_at IS NULL))
            LIMIT 2
            """, bindings: [key(operation), .text(binding.nodePlanSHA256), .text(binding.nodePlanSHA256),
                           key(binding.fencingToken), .bool(verified)])
    }
}
