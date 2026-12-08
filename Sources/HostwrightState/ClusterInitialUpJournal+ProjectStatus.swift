import Foundation

extension ClusterInitialUpJournal {
    package struct ProjectStatus: Equatable, Sendable {
        package struct Node: Equatable, Sendable {
            package let binding: ClusterAssignmentBinding
            package let operation: UUID
            package let outcome: Outcome.Status
        }

        package let operation: UUID
        package let operationKind: String
        package let inputs: ClusterAssignmentRecoveryInputs
        package let nodes: [UUID: Node]
    }

    struct LifecycleTail {
        let running: Entry
        let stopped: Entry?
        let kind: TeardownKind?
        let start: RetainedStart?

        var teardownBase: Entry? {
            get throws {
                guard let start else { return running }
                return try start.completedNodes.count == start.plan.nodes.count ? start.entry : nil
            }
        }
    }

    package func teardownBase(project: UUID, authority: ClusterWorkerRemovalAuthority) throws -> Entry? {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try Self.requireAuthority(authority, on: connection)
                guard let base = try Self.lifecycleTail(project: project, authority: authority, on: connection)?.teardownBase,
                      base.options.matches(authority) else { return nil }
                return base
            }
        }
    }

    package func stoppedPredecessorForStatus(project: UUID, operation: UUID, authority: ClusterWorkerRemovalAuthority) throws -> Entry? {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try Self.requireAuthority(authority, on: connection)
                guard let tail = try Self.lifecycleTail(project: project, authority: authority, on: connection),
                      tail.start == nil, tail.stopped?.operationUUID == operation else { return nil }
                return tail.running
            }
        }
    }

    static func lifecycleTail(project: UUID, authority: ClusterWorkerRemovalAuthority, on connection: SQLiteConnection) throws -> LifecycleTail? {
        guard var running = try load(project: project, on: connection), running.options.matchesStatusAuthority(authority) else { return nil }
        var consumed: LifecycleTail?
        var visited = 0
        let tail: LifecycleTail
        while true {
            let down = try teardownEntryForStatus(running, authority: authority, kind: .down, on: connection)
            let stop = try teardownEntryForStatus(running, authority: authority, kind: .stop, on: connection)
            guard down == nil || stop == nil else { throw ClusterAssignmentStateError.invalidBinding }
            guard let stopped = down ?? stop else {
                tail = consumed ?? LifecycleTail(running: running, stopped: nil, kind: nil, start: nil)
                break
            }
            let kind: TeardownKind = down == nil ? .stop : .down
            let start = try readRetainedStart(project: project, after: stopped.operationUUID, on: connection)
            let candidate = LifecycleTail(running: running, stopped: stopped, kind: kind, start: start)
            visited += 1
            guard let start else { tail = candidate; break }
            visited += 1
            guard start.plan.options.matchesStatusAuthority(authority), start.plan.previousOperationUUID == running.operationUUID,
                  start.plan.teardownPlanSHA256 == stopped.planSHA256, start.inputs == stopped.inputs,
                  start.plan.teardownKind == kind, start.plan.options.controlManifestPath == stopped.options.controlManifestPath,
                  stopped.outcomes.values.allSatisfy({ $0.status == .executed }),
                  start.plan.nodes.count == stopped.assignments.count,
                  Set(start.plan.nodes.map(\.nodeUUID)) == Set(stopped.assignments.keys) else { throw ClusterAssignmentStateError.invalidBinding }
            for node in start.plan.nodes {
                guard let predecessor = stopped.assignments[node.nodeUUID], predecessor.generation < Int64.max,
                      node.binding.generation == predecessor.generation + 1, node.binding.assignmentUUID != predecessor.assignmentUUID,
                      node.binding.fencingToken != predecessor.fencingToken else { throw ClusterAssignmentStateError.invalidBinding }
            }
            guard let completed = try candidate.teardownBase else { tail = candidate; break }
            running = completed
            consumed = candidate
        }
        let count = try connection.query("""
            SELECT count(*) FROM cluster_operation_groups WHERE project_uuid = ? AND (
                (direction = 'teardown' AND lifecycle_command IN ('down', 'stop')) OR
                (direction = 'start' AND lifecycle_command = 'start')
            )
            """, bindings: [key(project)])
        guard count == [[String(visited)]] else { throw ClusterAssignmentStateError.invalidBinding }
        return tail
    }

    package func projectStatus(project: UUID, authority: ClusterWorkerRemovalAuthority) throws -> ProjectStatus? {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try Self.projectStatus(project: project, authority: authority, on: connection)
            }
        }
    }

    static func projectStatus(project: UUID, authority: ClusterWorkerRemovalAuthority, on connection: SQLiteConnection) throws -> ProjectStatus? {
        try requireAuthority(authority, on: connection)
        guard let tail = try lifecycleTail(project: project, authority: authority, on: connection) else { return nil }
        let entry = try tail.start?.entry ?? tail.stopped ?? tail.running
        let nodes = Dictionary(uniqueKeysWithValues: try entry.assignments.map { node, binding in
            guard let outcome = entry.outcomes[node] else { throw ClusterAssignmentStateError.invalidBinding }
            return (node, ProjectStatus.Node(binding: binding, operation: entry.operationUUID, outcome: outcome.status))
        })
        return ProjectStatus(operation: entry.operationUUID, operationKind: tail.start == nil ? tail.kind?.rawValue ?? "up" : "start",
                             inputs: entry.inputs, nodes: nodes)
    }
}
