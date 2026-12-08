import Crypto
import Foundation
import HostwrightControlPlane

extension ClusterInitialUpJournal {
    package struct RetainedStartPlan: Codable, Equatable, Sendable {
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
        package let previousOperationUUID: UUID
        package let teardownOperationUUID: UUID
        package let teardownKind: TeardownKind
        package let teardownPlanSHA256: String
        package let teardownScheduleSHA256: String
        package let options: Options
        package let operatorGeneration: Int
        package let nodes: [Node]

        package init(
            projectUUID: UUID, operationUUID: UUID, previousOperationUUID: UUID, teardownOperationUUID: UUID,
            teardownKind: TeardownKind, teardownPlanSHA256: String, teardownScheduleSHA256: String,
            options: Options, operatorGeneration: Int, nodes: [Node]
        ) {
            self.projectUUID = projectUUID
            self.operationUUID = operationUUID
            self.previousOperationUUID = previousOperationUUID
            self.teardownOperationUUID = teardownOperationUUID
            self.teardownKind = teardownKind
            self.teardownPlanSHA256 = teardownPlanSHA256
            self.teardownScheduleSHA256 = teardownScheduleSHA256
            self.options = options
            self.operatorGeneration = operatorGeneration
            self.nodes = nodes.sorted { $0.nodeUUID.uuidString < $1.nodeUUID.uuidString }
        }

        package func sha256() throws -> String {
            let bytes = Data("hostwright.cluster.retained-start.v1\n".utf8) + (try ControlPlaneCanonicalJSON.encode(self))
            return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        }
    }

    package struct RetainedStart: Equatable, Sendable {
        package let plan: RetainedStartPlan
        package let inputs: ClusterAssignmentRecoveryInputs
        package let completedNodes: Set<UUID>

        var entry: Entry {
            get throws {
                let assignments = Dictionary(uniqueKeysWithValues: plan.nodes.map { ($0.nodeUUID, $0.binding) })
                return Entry(operationUUID: plan.operationUUID, projectUUID: plan.projectUUID, planSHA256: try plan.sha256(), inputs: inputs,
                    options: plan.options, assignments: assignments, outcomes: Dictionary(uniqueKeysWithValues: plan.nodes.map {
                        ($0.nodeUUID, Outcome(status: completedNodes.contains($0.nodeUUID) ? .executed : .pending))
                    }))
            }
        }
    }

    private struct RetainedStartLineage: Codable, Equatable {
        let teardownOperationUUID: UUID
    }

    package func beginRetainedStart(
        _ plan: RetainedStartPlan, confirmation: String, schedule: ClusterDownReplicaSchedule, authority: ClusterWorkerRemovalAuthority,
        controlIntent: OperationGroupRecord? = nil, restartOperation: UUID? = nil
    ) throws -> RetainedStart {
        let digest = try plan.sha256()
        guard digest == confirmation else { throw ClusterAssignmentStateError.invalidBinding }
        let control = plan.nodes.first { $0.nodeUUID == authority.controlNodeUUID }?.binding
        guard (control != nil) == (controlIntent != nil) else { throw ClusterAssignmentStateError.invalidBinding }
        if let control, let controlIntent {
            try Self.validateControlIntent(controlIntent, command: "start", binding: control, operation: plan.operationUUID)
        }
        return try store.withValidatedConnection { connection in
            try connection.transaction {
                let stopped = try Self.requireRetainedStartBase(plan, schedule: schedule, authority: authority, on: connection)
                try Self.requireRestartStart(restartOperation, start: plan, authority: authority, on: connection)
                if let saved = try Self.readRetainedStart(project: plan.projectUUID, after: plan.teardownOperationUUID, on: connection) {
                    guard saved.plan == plan else { throw ClusterAssignmentStateError.conflictingReplay }
                    if let control, let controlIntent {
                        try persistControlIntent(controlIntent, binding: control, operation: plan.operationUUID,
                            node: authority.controlNodeUUID, on: connection, requireExisting: true)
                    }
                    return saved
                }
                for node in plan.nodes { try Self.requireStartWorker(node, authority: authority, on: connection) }
                let lineage = RetainedStartLineage(teardownOperationUUID: plan.teardownOperationUUID)
                try connection.run("""
                    INSERT INTO cluster_operation_groups (
                        cluster_operation_uuid, project_uuid, cluster_plan_sha256, direction, lifecycle_command,
                        canonical_manifest, placement_map_json, execution_options_json, node_outcomes_json
                    ) VALUES (?, ?, ?, 'start', 'start', ?, ?, ?, ?)
                    """, bindings: [Self.key(plan.operationUUID), Self.key(plan.projectUUID), .text(digest),
                        .text(stopped.inputs.canonicalManifest), .text(stopped.inputs.canonicalPlacementMapJSON),
                        .text(try Self.encode(lineage)), .text(try Self.encode(plan))])
                for node in plan.nodes {
                    let binding = node.binding
                    try connection.run("""
                        INSERT INTO cluster_assignments (
                            assignment_uuid, cluster_operation_uuid, project_uuid, node_uuid, generation, fencing_token,
                            slice_sha256, manifest_sha256, node_plan_sha256, state
                        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 'pending')
                        """, bindings: [Self.key(binding.assignmentUUID), Self.key(plan.operationUUID), Self.key(plan.projectUUID),
                            Self.key(node.nodeUUID), .int64(binding.generation), Self.key(binding.fencingToken),
                            .text(binding.placementMapSHA256), .text(binding.manifestSHA256), .text(binding.nodePlanSHA256)])
                    let event = try EventLedger.clusterRecord(.assignmentPlanned,
                        operation: .init(clusterOperationUUID: plan.operationUUID), nodeUUID: node.nodeUUID)
                    try EventLedger.insert(event.redacted(), on: connection)
                }
                if let control, let controlIntent {
                    try persistControlIntent(controlIntent, binding: control, operation: plan.operationUUID,
                        node: authority.controlNodeUUID, on: connection)
                }
                return RetainedStart(plan: plan, inputs: stopped.inputs, completedNodes: [])
            }
        }
    }

    package func loadRetainedStart(
        project: UUID, after teardown: UUID, schedule: ClusterDownReplicaSchedule, authority: ClusterWorkerRemovalAuthority
    ) throws -> RetainedStart? {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try Self.requireAuthority(authority, on: connection)
                guard let saved = try Self.readRetainedStart(project: project, after: teardown, on: connection) else { return nil }
                _ = try Self.requireRetainedStartBase(saved.plan, schedule: schedule, authority: authority, on: connection)
                return saved
            }
        }
    }

    package func requireControlStart(
        _ plan: RetainedStartPlan, binding: ClusterAssignmentBinding, schedule: ClusterDownReplicaSchedule,
        authority: ClusterWorkerRemovalAuthority
    ) throws -> ClusterAcceptedAssignment {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try Self.requireControlStart(plan, binding: binding, schedule: schedule, authority: authority, on: connection)
            }
        }
    }

    static func requireControlStart(
        _ plan: RetainedStartPlan, binding: ClusterAssignmentBinding, schedule: ClusterDownReplicaSchedule,
        authority: ClusterWorkerRemovalAuthority, on connection: SQLiteConnection
    ) throws -> ClusterAcceptedAssignment {
        let stopped = try requireRetainedStartBase(plan, schedule: schedule, authority: authority, on: connection)
        let node = authority.controlNodeUUID
        guard let saved = try readRetainedStart(project: plan.projectUUID, after: plan.teardownOperationUUID, on: connection),
              saved.plan == plan, plan.nodes.first(where: { $0.nodeUUID == node })?.binding == binding,
              try hasControlStartIntent(binding, operation: plan.operationUUID, on: connection) else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        return .init(binding: binding, inputs: stopped.inputs, nodeUUID: node, controlNodeUUID: node, clusterOperationUUID: plan.operationUUID)
    }

    package func recordRetainedStartReceipt(
        _ plan: RetainedStartPlan, node: RetainedStartPlan.Node, schedule: ClusterDownReplicaSchedule,
        authority: ClusterWorkerRemovalAuthority, latencyMilliseconds: UInt64? = nil
    ) throws -> RetainedStart {
        try store.withValidatedConnection { connection in
            try connection.transaction {
                _ = try Self.requireRetainedStartBase(plan, schedule: schedule, authority: authority, on: connection)
                guard let saved = try Self.readRetainedStart(project: plan.projectUUID, after: plan.teardownOperationUUID, on: connection),
                      saved.plan == plan, plan.nodes.contains(node) else { throw ClusterAssignmentStateError.staleAssignment }
                try Self.requireStartWorker(node, authority: authority, on: connection)
                if node.nodeUUID == authority.controlNodeUUID {
                    guard try Self.hasControlStartIntent(node.binding, operation: plan.operationUUID, verified: true, on: connection) else {
                        throw ClusterAssignmentStateError.staleAssignment
                    }
                }
                guard !saved.completedNodes.contains(node.nodeUUID) else { return saved }
                try connection.run("""
                    UPDATE cluster_assignments SET state = 'executed'
                    WHERE cluster_operation_uuid = ? AND node_uuid = ? AND state = 'pending'
                    """, bindings: [Self.key(plan.operationUUID), Self.key(node.nodeUUID)])
                try EventLedger.insertAssignmentCompletion(operation: plan.operationUUID, node: node.nodeUUID, timestamp: Date(),
                    latencyMilliseconds: latencyMilliseconds, on: connection)
                return RetainedStart(plan: saved.plan, inputs: saved.inputs, completedNodes: saved.completedNodes.union([node.nodeUUID]))
            }
        }
    }

    private static func requireRetainedStartBase(
        _ plan: RetainedStartPlan, schedule: ClusterDownReplicaSchedule, authority: ClusterWorkerRemovalAuthority, on connection: SQLiteConnection
    ) throws -> Entry {
        try requireAuthority(authority, on: connection)
        guard plan.options.matches(authority), plan.options.recoveryAuthorization == nil, plan.operatorGeneration > 0,
              (1...300).contains(plan.options.timeoutSeconds), (1...32).contains(plan.options.parallelism),
              plan.operationUUID != plan.teardownOperationUUID, plan.operationUUID != plan.previousOperationUUID,
              try plan.teardownScheduleSHA256 == schedule.sha256(),
              let tail = try lifecycleTail(project: plan.projectUUID, authority: authority, on: connection),
              tail.running.operationUUID == plan.previousOperationUUID,
              tail.stopped?.operationUUID == plan.teardownOperationUUID,
              tail.start == nil || tail.start?.plan == plan,
              case let previous = tail.running,
              let stopped = try loadTeardown(previous, schedule: schedule, authority: authority, kind: plan.teardownKind, on: connection),
              stopped.nextWave == schedule.waves.count, stopped.entry.operationUUID == plan.teardownOperationUUID,
              stopped.entry.planSHA256 == plan.teardownPlanSHA256, plan.options.controlManifestPath == stopped.entry.options.controlManifestPath,
              try !hasUnsettledDisruptions(project: plan.projectUUID, on: connection) else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        try requireCurrentOperator(plan.options.subject, generation: plan.operatorGeneration, on: connection)
        let control = authority.controlNodeUUID
        let workerKeys = Set(Set(stopped.entry.assignments.keys).subtracting([control]).map { $0.uuidString.lowercased() })
        if let delegated = plan.options.delegatedImageTrust {
            guard Set(delegated.keys) == workerKeys else { throw ClusterAssignmentStateError.invalidBinding }
            for bundle in delegated.values { try bundle.validate() }
        }
        guard plan.nodes.count == stopped.entry.assignments.count, Set(plan.nodes.map(\.nodeUUID)) == Set(stopped.entry.assignments.keys),
              plan.nodes == plan.nodes.sorted(by: { $0.nodeUUID.uuidString < $1.nodeUUID.uuidString }) else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        for node in plan.nodes {
            let binding = node.binding
            guard let prior = stopped.entry.assignments[node.nodeUUID], prior.generation < Int64.max,
                  binding.projectUUID == plan.projectUUID, binding.generation == prior.generation + 1,
                  binding.assignmentUUID != prior.assignmentUUID, binding.fencingToken != prior.fencingToken,
                  (node.serverSHA256 == nil) == (node.nodeUUID == control),
                  node.serverSHA256.map({ $0.wholeMatch(of: /[0-9a-f]{64}/) != nil }) ?? true else {
                throw ClusterAssignmentStateError.invalidBinding
            }
            try stopped.entry.inputs.requireMatching(binding)
            let competing = try connection.query("""
                SELECT 1 FROM cluster_assignments
                WHERE project_uuid = ? AND node_uuid = ? AND generation > ? AND cluster_operation_uuid <> ? LIMIT 1
                """, bindings: [key(plan.projectUUID), key(node.nodeUUID), .int64(prior.generation), key(plan.operationUUID)])
            guard competing.isEmpty else { throw ClusterAssignmentStateError.staleAssignment }
        }
        return stopped.entry
    }

    static func readRetainedStart(project: UUID, after teardown: UUID, on connection: SQLiteConnection) throws -> RetainedStart? {
        let rows = try connection.query("""
            SELECT cluster_operation_uuid, cluster_plan_sha256, canonical_manifest, placement_map_json, node_outcomes_json
            FROM cluster_operation_groups WHERE project_uuid = ? AND direction = 'start' AND lifecycle_command = 'start'
                AND lower(json_extract(execution_options_json, '$.teardownOperationUUID')) = ? LIMIT 2
            """, bindings: [key(project), key(teardown)])
        guard let row = rows.first else { return nil }
        guard rows.count == 1, let operation = uuid(row[0]), let digest = row[1], let manifest = row[2],
              let placement = row[3], let payload = row[4] else { throw ClusterAssignmentStateError.invalidBinding }
        let plan = try JSONDecoder().decode(RetainedStartPlan.self, from: Data(payload.utf8))
        let inputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: manifest, canonicalPlacementMapJSON: placement)
        guard plan.projectUUID == project, plan.operationUUID == operation, plan.teardownOperationUUID == teardown,
              !plan.nodes.isEmpty, try plan.sha256() == digest else { throw ClusterAssignmentStateError.invalidBinding }
        let assignments = try connection.query("""
            SELECT node_uuid, assignment_uuid, generation, fencing_token, slice_sha256, manifest_sha256, node_plan_sha256, state
            FROM cluster_assignments WHERE cluster_operation_uuid = ? AND project_uuid = ?
            """, bindings: [key(operation), key(project)])
        guard assignments.count == plan.nodes.count else { throw ClusterAssignmentStateError.invalidBinding }
        let byNode = Dictionary(assignments.compactMap { record in uuid(record[0]).map { ($0, record) } },
            uniquingKeysWith: { first, _ in first })
        guard byNode.count == assignments.count else { throw ClusterAssignmentStateError.invalidBinding }
        var complete: Set<UUID> = []
        for node in plan.nodes {
            let binding = node.binding
            guard let record = byNode[node.nodeUUID], uuid(record[1]) == binding.assignmentUUID, record[2].flatMap(Int64.init) == binding.generation,
                  uuid(record[3]) == binding.fencingToken, record[4] == binding.placementMapSHA256, record[5] == binding.manifestSHA256,
                  record[6] == binding.nodePlanSHA256, let state = record[7], state == "pending" || state == "executed" else {
                throw ClusterAssignmentStateError.invalidBinding
            }
            try inputs.requireMatching(binding)
            if state == "executed" { complete.insert(node.nodeUUID) }
        }
        return RetainedStart(plan: plan, inputs: inputs, completedNodes: complete)
    }

    private static func hasControlStartIntent(
        _ binding: ClusterAssignmentBinding, operation: UUID, verified: Bool = false, on connection: SQLiteConnection
    ) throws -> Bool {
        try connection.query("""
            SELECT 1 FROM operation_groups
            WHERE operation_id = ? AND group_kind = 'lifecycle-v1' AND planned_action_type = 'start'
                AND group_idempotency_key = ? AND plan_hash = ? AND fencing_token = ?
                AND (? = 0 OR (status = 'succeeded' AND checkpoint = 'verified' AND lock_owner IS NULL AND lock_expires_at IS NULL))
            LIMIT 2
            """, bindings: [key(operation), .text(binding.nodePlanSHA256), .text(binding.nodePlanSHA256),
                key(binding.fencingToken), .bool(verified)]) == [["1"]]
    }

    private static func requireStartWorker(_ node: RetainedStartPlan.Node, authority: ClusterWorkerRemovalAuthority, on connection: SQLiteConnection) throws {
        guard node.nodeUUID != authority.controlNodeUUID else { return }
        guard let leaf = node.serverSHA256, let now = ClusterNodeRepository.milliseconds(Date()) else {
            throw ClusterAssignmentStateError.invalidAuthority
        }
        try ClusterWorkerRemovalRepository.requireActiveWorker(
            node.nodeUUID, authority: authority, presentedLeaf: .server(leaf), nowMilliseconds: now, on: connection
        )
    }
}
