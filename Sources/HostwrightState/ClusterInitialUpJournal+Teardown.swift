import Foundation
import HostwrightObservability

extension ClusterInitialUpJournal {
    package enum TeardownKind: String, Codable, Sendable {
        case down, stop
    }

    package struct Teardown: Equatable, Sendable {
        package let entry: Entry
        package let kind: TeardownKind
        package let operatorGeneration: Int?
        package let previousOperationUUID: UUID
        package let nextWave: Int
        package let verifiedNodesInWave: Set<UUID>
    }

    private struct TeardownScope: Codable, Equatable {
        let previousOperationUUID: UUID
        let scheduleSHA256: String
        let options: Options
        let operatorGeneration: Int?
    }

    private struct TeardownProgress: Codable {
        var nextWave = 0
        var verifiedNodes: [UUID] = []

        func pendingNodes(in schedule: ClusterDownReplicaSchedule) throws -> Set<UUID> {
            guard (0...schedule.waves.count).contains(nextWave),
                  verifiedNodes == verifiedNodes.sorted(by: { $0.uuidString < $1.uuidString }) else {
                throw ClusterAssignmentStateError.invalidBinding
            }
            let verified = Set(verifiedNodes)
            let wave = nextWave == schedule.waves.count ? [] : schedule.waves[nextWave]
            let current = Set(wave.map(\.nodeUUID))
            guard verified.count == verifiedNodes.count, verified.isSubset(of: current),
                  current.isEmpty || current != verified else { throw ClusterAssignmentStateError.invalidBinding }
            let later = Set(schedule.waves.dropFirst(nextWave + 1).joined().map(\.nodeUUID))
            return current.subtracting(verified).union(later)
        }
    }

    package func beginTeardown(
        operation: UUID, previous: Entry, planSHA256: String, options: Options, assignments: [UUID: ClusterAssignmentBinding],
        leaves: [UUID: String], schedule: ClusterDownReplicaSchedule, authority: ClusterWorkerRemovalAuthority,
        operatorGeneration: Int? = nil, controlIntent: OperationGroupRecord? = nil, kind: TeardownKind = .down,
        restart: (plan: RestartPlan, confirmation: String)? = nil
    ) throws -> Teardown {
        let project = previous.projectUUID
        let nodes = Set(assignments.keys)
        let control = authority.controlNodeUUID
        guard (kind == .down || (operatorGeneration ?? 0) > 0),
              previous.options.matches(authority), options.matches(authority), options.recoveryAuthorization == nil,
              previous.outcomes.values.allSatisfy({ $0.status == .executed }),
              operation != previous.operationUUID, nodes == Set(previous.assignments.keys), nodes.subtracting([control]) == Set(leaves.keys),
              (controlIntent != nil) == nodes.contains(control), (options.controlManifestPath != nil) == nodes.contains(control),
              options.controlManifestPath == previous.options.controlManifestPath, planSHA256.wholeMatch(of: /[0-9a-f]{64}/) != nil,
              let now = ClusterNodeRepository.milliseconds(Date()) else { throw ClusterAssignmentStateError.invalidBinding }
        if let controlIntent, let binding = assignments[control] {
            try Self.validateControlIntent(controlIntent, command: kind.rawValue, binding: binding, operation: operation)
        }
        try schedule.requireMatchingPlacements(in: previous.inputs, project: project, nodes: nodes)
        for (node, binding) in assignments {
            guard let prior = previous.assignments[node], prior.generation < Int64.max, binding.generation == prior.generation + 1,
                  binding.assignmentUUID != prior.assignmentUUID, binding.fencingToken != prior.fencingToken,
                  binding.projectUUID == project else { throw ClusterAssignmentStateError.invalidBinding }
            try previous.inputs.requireMatching(binding)
        }
        let scope = TeardownScope(previousOperationUUID: previous.operationUUID, scheduleSHA256: try schedule.sha256(), options: options,
                                  operatorGeneration: kind == .stop ? operatorGeneration : nil)
        if let restart, try restart.plan.sha256() != restart.confirmation {
            throw ClusterAssignmentStateError.invalidBinding
        }
        return try store.withValidatedConnection { connection in
            try connection.transaction {
                try Self.requireAuthority(authority, on: connection)
                try Self.requireCurrentOperator(options.subject, generation: operatorGeneration, on: connection)
                guard let tail = try Self.lifecycleTail(project: project, authority: authority, on: connection),
                      try tail.teardownBase == previous else { throw ClusterAssignmentStateError.staleAssignment }
                let persistRestart = try Self.prepareRestartStop(restart?.plan, previous: previous, operation: operation,
                    planSHA256: planSHA256, options: options, assignments: assignments, leaves: leaves, scheduleSHA256: scope.scheduleSHA256,
                    operatorGeneration: operatorGeneration, kind: kind, authority: authority, on: connection)
                if let saved = try Self.loadTeardown(previous, schedule: schedule, authority: authority, kind: kind, on: connection) {
                    guard !persistRestart, saved.entry.operationUUID == operation, saved.entry.planSHA256 == planSHA256,
                          saved.entry.options == options, saved.entry.assignments == assignments,
                          saved.operatorGeneration == scope.operatorGeneration else {
                        throw ClusterAssignmentStateError.conflictingReplay
                    }
                    if let controlIntent, let binding = assignments[control] {
                        try persistControlIntent(controlIntent, binding: binding, operation: operation, node: control,
                                                 on: connection, requireExisting: true)
                    }
                    return saved
                }
                guard (tail.stopped == nil || tail.start != nil),
                      try !Self.hasUnsettledDisruptions(project: project, on: connection) else {
                    throw ClusterAssignmentStateError.staleAssignment
                }
                for (node, leaf) in leaves {
                    try ClusterWorkerRemovalRepository.requireActiveWorker(
                        node, authority: authority, presentedLeaf: .server(leaf), nowMilliseconds: now, on: connection
                    )
                }
                if persistRestart, let restart {
                    try Self.persistRestart(restart.plan, inputs: previous.inputs, on: connection)
                }
                try connection.run("""
                    INSERT INTO cluster_operation_groups (
                        cluster_operation_uuid, project_uuid, cluster_plan_sha256, direction, lifecycle_command,
                        canonical_manifest, placement_map_json, execution_options_json, node_outcomes_json
                    ) VALUES (?, ?, ?, 'teardown', ?, ?, ?, ?, ?)
                    """, bindings: [
                        Self.key(operation), Self.key(project), .text(planSHA256), .text(kind.rawValue), .text(previous.inputs.canonicalManifest),
                        .text(previous.inputs.canonicalPlacementMapJSON), .text(try Self.encode(scope)), .text(try Self.encode(TeardownProgress()))
                    ])
                let context = ClusterOperationContext(clusterOperationUUID: operation)
                for (node, binding) in assignments.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
                    try connection.run("""
                        INSERT INTO cluster_assignments (
                            assignment_uuid, cluster_operation_uuid, project_uuid, node_uuid, generation, fencing_token,
                            slice_sha256, manifest_sha256, node_plan_sha256, state
                        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 'pending')
                        """, bindings: [
                            Self.key(binding.assignmentUUID), Self.key(operation), Self.key(project), Self.key(node),
                            .int64(binding.generation), Self.key(binding.fencingToken), .text(binding.placementMapSHA256),
                            .text(binding.manifestSHA256), .text(binding.nodePlanSHA256)
                        ])
                    let planned = try EventLedger.clusterRecord(.assignmentPlanned, operation: context, nodeUUID: node)
                    try EventLedger.insert(planned.redacted(), on: connection)
                }
                if let controlIntent, let binding = assignments[control] {
                    try persistControlIntent(controlIntent, binding: binding, operation: operation, node: control, on: connection)
                }
                guard let saved = try Self.loadTeardown(previous, schedule: schedule, authority: authority, kind: kind, on: connection) else {
                    throw ClusterAssignmentStateError.invalidBinding
                }
                return saved
            }
        }
    }

    package func loadTeardown(
        project: UUID, schedule: ClusterDownReplicaSchedule, authority: ClusterWorkerRemovalAuthority, kind: TeardownKind = .down
    ) throws -> Teardown? {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try Self.requireAuthority(authority, on: connection)
                guard let tail = try Self.lifecycleTail(project: project, authority: authority, on: connection),
                      tail.kind == kind, tail.running.options.matches(authority) else { return nil }
                return try Self.loadTeardown(tail.running, schedule: schedule, authority: authority, kind: kind, on: connection)
            }
        }
    }

    package func loadTeardown(
        following previous: Entry, schedule: ClusterDownReplicaSchedule, authority: ClusterWorkerRemovalAuthority, kind: TeardownKind
    ) throws -> Teardown? {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try Self.requireAuthority(authority, on: connection)
                guard try Self.lifecycleTail(project: previous.projectUUID, authority: authority, on: connection)?.teardownBase == previous else {
                    throw ClusterAssignmentStateError.staleAssignment
                }
                return try Self.loadTeardown(previous, schedule: schedule, authority: authority, kind: kind, on: connection)
            }
        }
    }

    package func recordTeardownReceipt(
        operation: UUID, wave: Int, node: UUID, binding: ClusterAssignmentBinding, placements: Set<UUID>,
        leaf: String, schedule: ClusterDownReplicaSchedule, authority: ClusterWorkerRemovalAuthority, operatorGeneration: Int? = nil,
        latencyMilliseconds: UInt64? = nil, kind: TeardownKind = .down
    ) throws -> Teardown {
        try recordTeardownReceipt(operation: operation, wave: wave, node: node, binding: binding, placements: placements,
            source: .worker(leaf: leaf), schedule: schedule, authority: authority, operatorGeneration: operatorGeneration,
            latencyMilliseconds: latencyMilliseconds, kind: kind)
    }

    enum TeardownReceiptSource {
        case worker(leaf: String)
        case control(predecessor: ClusterAssignmentBinding, previousOperation: UUID, manifestPath: String)
    }

    func recordTeardownReceipt(
        operation: UUID, wave: Int, node: UUID, binding: ClusterAssignmentBinding, placements: Set<UUID>,
        source: TeardownReceiptSource, schedule: ClusterDownReplicaSchedule, authority: ClusterWorkerRemovalAuthority,
        operatorGeneration: Int?, latencyMilliseconds: UInt64?, kind: TeardownKind = .down
    ) throws -> Teardown {
        let timestamp = Date()
        guard schedule.waves.indices.contains(wave), let now = ClusterNodeRepository.milliseconds(timestamp) else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        let receipts = schedule.waves[wave].filter { $0.nodeUUID == node }
        guard !receipts.isEmpty, placements == Set(receipts.map(\.placementID)) else { throw ClusterAssignmentStateError.invalidBinding }
        return try store.withValidatedConnection { connection in
            try connection.transaction {
                try Self.requireAuthority(authority, on: connection)
                if case .worker(let leaf) = source {
                    try ClusterWorkerRemovalRepository.requireActiveWorker(
                        node, authority: authority, presentedLeaf: .server(leaf), nowMilliseconds: now, on: connection
                    )
                }
                guard let active = try Self.lifecycleTail(project: binding.projectUUID, authority: authority, on: connection),
                      active.start == nil, active.stopped?.operationUUID == operation,
                      case let previous = active.running, previous.options.matches(authority),
                      let saved = try Self.loadTeardown(previous, schedule: schedule, authority: authority, kind: kind, on: connection), saved.entry.operationUUID == operation,
                      saved.entry.assignments[node] == binding, wave <= saved.nextWave,
                      kind == .down || saved.operatorGeneration == operatorGeneration else {
                    throw ClusterAssignmentStateError.staleAssignment
                }
                if case .control(let predecessor, let previousOperation, let manifestPath) = source {
                    guard node == authority.controlNodeUUID, previous.assignments[node] == predecessor,
                          previous.operationUUID == previousOperation, saved.entry.options.controlManifestPath == manifestPath else {
                        throw ClusterAssignmentStateError.staleAssignment
                    }
                }
                try Self.requireCurrentOperator(saved.entry.options.subject, generation: operatorGeneration, on: connection)
                guard wave == saved.nextWave, !saved.verifiedNodesInWave.contains(node) else { return saved }
                let verified = saved.verifiedNodesInWave.union([node])
                let advance = verified == Set(schedule.waves[wave].map(\.nodeUUID))
                let progress = TeardownProgress(nextWave: wave + (advance ? 1 : 0),
                                                verifiedNodes: advance ? [] : verified.sorted { $0.uuidString < $1.uuidString })
                let pending = try progress.pendingNodes(in: schedule)
                for (completed, prior) in saved.entry.outcomes.sorted(by: { $0.key.uuidString < $1.key.uuidString })
                    where prior.status != .executed && !pending.contains(completed) {
                    try connection.run("""
                        UPDATE cluster_assignments SET state = 'executed' WHERE cluster_operation_uuid = ? AND node_uuid = ?
                        """, bindings: [Self.key(operation), Self.key(completed)])
                    try EventLedger.insertAssignmentCompletion(operation: operation, node: completed, timestamp: timestamp,
                        latencyMilliseconds: completed == node ? latencyMilliseconds : nil, on: connection)
                }
                try connection.run("""
                    UPDATE cluster_operation_groups SET node_outcomes_json = ? WHERE cluster_operation_uuid = ?
                    """, bindings: [.text(try Self.encode(progress)), Self.key(operation)])
                guard let result = try Self.loadTeardown(previous, schedule: schedule, authority: authority, kind: kind, on: connection) else {
                    throw ClusterAssignmentStateError.staleAssignment
                }
                return result
            }
        }
    }

    static func requireCurrentOperator(_ subject: String, generation: Int?, on connection: SQLiteConnection) throws {
        guard let generation else { return }
        guard try connection.query(
            """
            SELECT 1 FROM peer_identities
            WHERE subject_id = ? AND generation = ? AND revoked_at IS NULL
                AND (credential_expires_at IS NULL OR julianday(credential_expires_at) > julianday('now'))
            """, bindings: [.text(subject), .int(generation)]
        ) == [["1"]] else { throw ClusterAssignmentStateError.invalidAuthority }
    }

    static func loadTeardown(
        _ previous: Entry, schedule: ClusterDownReplicaSchedule, authority: ClusterWorkerRemovalAuthority,
        kind: TeardownKind = .down, on connection: SQLiteConnection
    ) throws -> Teardown? {
        guard let (entry, scope, progress) = try readTeardownEntry(previous, authority: authority, kind: kind, on: connection) else { return nil }
        let nodes = Set(previous.assignments.keys)
        guard scope.scheduleSHA256 == (try schedule.sha256()) else { throw ClusterAssignmentStateError.invalidBinding }
        try schedule.requireMatchingPlacements(in: previous.inputs, project: previous.projectUUID, nodes: nodes)
        let pending = try progress.pendingNodes(in: schedule)
        guard entry.outcomes.allSatisfy({ pending.contains($0.key) ? $0.value.status == .pending : $0.value.status == .executed }) else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        return Teardown(entry: entry, kind: kind, operatorGeneration: scope.operatorGeneration, previousOperationUUID: previous.operationUUID, nextWave: progress.nextWave,
                        verifiedNodesInWave: Set(progress.verifiedNodes))
    }

    static func teardownEntryForStatus(
        _ previous: Entry, authority: ClusterWorkerRemovalAuthority, kind: TeardownKind, on connection: SQLiteConnection
    ) throws -> Entry? {
        try readTeardownEntry(previous, authority: authority, kind: kind, on: connection, allowsHistoricalEpoch: true)?.0
    }

    private static func readTeardownEntry(
        _ previous: Entry, authority: ClusterWorkerRemovalAuthority, kind: TeardownKind, on connection: SQLiteConnection,
        allowsHistoricalEpoch: Bool = false
    ) throws -> (Entry, TeardownScope, TeardownProgress)? {
        let project = previous.projectUUID
        let rows = try connection.query("""
            SELECT cluster_operation_uuid, cluster_plan_sha256, canonical_manifest, placement_map_json,
                   execution_options_json, node_outcomes_json
            FROM cluster_operation_groups WHERE project_uuid = ? AND direction = 'teardown' AND lifecycle_command = ?
                AND lower(json_extract(execution_options_json, '$.previousOperationUUID')) = ?
            LIMIT 2
            """, bindings: [key(project), .text(kind.rawValue), key(previous.operationUUID)])
        guard let row = rows.first else { return nil }
        guard rows.count == 1, let operation = uuid(row[0]), let hash = row[1], row[2] == previous.inputs.canonicalManifest,
              row[3] == previous.inputs.canonicalPlacementMapJSON, let options = row[4], let outcomes = row[5] else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        let scope = try JSONDecoder().decode(TeardownScope.self, from: Data(options.utf8))
        let progress = try JSONDecoder().decode(TeardownProgress.self, from: Data(outcomes.utf8))
        let nodes = Set(previous.assignments.keys)
        let currentScope = allowsHistoricalEpoch ? scope.options.matchesStatusAuthority(authority) : scope.options.matches(authority)
        guard scope.previousOperationUUID == previous.operationUUID, currentScope, scope.options.recoveryAuthorization == nil,
              kind == .down ? scope.operatorGeneration == nil : (scope.operatorGeneration ?? 0) > 0,
              scope.options.controlManifestPath == previous.options.controlManifestPath,
              (scope.options.controlManifestPath != nil) == nodes.contains(authority.controlNodeUUID) else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        var assignments: [UUID: ClusterAssignmentBinding] = [:]
        var perNode: [UUID: Outcome] = [:]
        for assignment in try connection.query("""
            SELECT node_uuid, assignment_uuid, fencing_token, generation, manifest_sha256, slice_sha256, node_plan_sha256, state
            FROM cluster_assignments WHERE cluster_operation_uuid = ? AND project_uuid = ?
            """, bindings: [key(operation), key(project)]) {
            guard let node = uuid(assignment[0]), let prior = previous.assignments[node], let identifier = uuid(assignment[1]),
                  let fence = uuid(assignment[2]), let generation = assignment[3].flatMap(Int64.init), prior.generation < Int64.max,
                  generation == prior.generation + 1, identifier != prior.assignmentUUID, fence != prior.fencingToken,
                  let manifest = assignment[4], let placement = assignment[5], let plan = assignment[6] else {
                throw ClusterAssignmentStateError.invalidBinding
            }
            guard let status = assignment[7].flatMap(Outcome.Status.init(rawValue:)),
                  status == .pending || status == .executed else { throw ClusterAssignmentStateError.invalidBinding }
            let binding = try ClusterAssignmentBinding(
                assignmentUUID: identifier, projectUUID: project, generation: generation, fencingToken: fence,
                manifestSHA256: manifest, placementMapSHA256: placement, nodePlanSHA256: plan
            )
            try previous.inputs.requireMatching(binding)
            assignments[node] = binding
            perNode[node] = Outcome(status: status)
        }
        guard Set(assignments.keys) == nodes else { throw ClusterAssignmentStateError.invalidBinding }
        let entry = Entry(operationUUID: operation, projectUUID: project, planSHA256: hash, inputs: previous.inputs,
                          options: scope.options, assignments: assignments, outcomes: perNode)
        return (entry, scope, progress)
    }
}
