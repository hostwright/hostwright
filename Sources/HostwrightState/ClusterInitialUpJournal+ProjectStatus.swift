import Foundation

extension ClusterInitialUpJournal {
    package func controlDNSProjects(after cursor: UUID?) throws -> (projects: [UUID], hasMore: Bool) {
        let pageSize = 4
        let projects = try store.withValidatedConnection(readOnly: true) { connection in
            try connection.query("""
                SELECT DISTINCT dns.project_uuid FROM network_dns_instances AS dns
                JOIN cluster_operation_groups AS up ON dns.project_uuid = up.project_uuid
                WHERE dns.lifecycle_state = 'available' AND dns.finalizer_state = 'active'
                    AND up.direction = 'start' AND up.lifecycle_command = 'up' AND dns.project_uuid > ?
                ORDER BY dns.project_uuid LIMIT ?
                """, bindings: [.text(cursor?.uuidString.lowercased() ?? ""), .int(pageSize + 1)]).map { row in
                    guard let project = row[0].flatMap(UUID.init(uuidString:)) else { throw ClusterAssignmentStateError.invalidBinding }
                    return project
                }
        }
        return (Array(projects.prefix(pageSize)), projects.count > pageSize)
    }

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

    package func deployedProjects(after cursor: UUID?, authority: ClusterWorkerRemovalAuthority) throws -> [UUID] {
        let start = cursor.map { Self.key($0) } ?? .text("")
        return try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try Self.requireAuthority(authority, on: connection)
                return try connection.query("""
                    SELECT project_uuid FROM cluster_operation_groups AS operation
                    WHERE direction = 'start' AND lifecycle_command = 'up' AND project_uuid > ?
                        AND json_extract(execution_options_json, '$.initialUpVersion') = 1
                        AND lower(json_extract(execution_options_json, '$.clusterUUID')) = ?
                        AND json_extract(execution_options_json, '$.authoritySHA256') = ?
                        AND json_extract(execution_options_json, '$.certificateGeneration') = ?
                        AND json_extract(execution_options_json, '$.membershipEpoch') BETWEEN 1 AND ?
                        AND EXISTS (
                            SELECT 1 FROM cluster_assignments AS assignment
                            WHERE assignment.cluster_operation_uuid = operation.cluster_operation_uuid AND assignment.state = 'executed'
                        )
                        AND NOT EXISTS (
                            SELECT 1 FROM cluster_operation_groups AS teardown
                            WHERE teardown.project_uuid = operation.project_uuid AND teardown.direction = 'teardown'
                                AND teardown.lifecycle_command = 'down'
                        )
                    ORDER BY project_uuid LIMIT 8
                    """, bindings: [
                        start, Self.key(authority.clusterUUID), .text(authority.authoritySHA256),
                        .int64(authority.authorityGeneration), .int64(authority.membershipEpoch)
                    ]).map { row in
                        guard let project = row[0].flatMap(UUID.init(uuidString:)) else { throw ClusterAssignmentStateError.invalidBinding }
                        return project
                    }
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
        if let saved = try loadReplacement(project: project, authority: authority, on: connection) {
            let reservation = saved.reservation
            let bindings = reservation.destinations.map { ($0.node, $0.binding) } + reservation.peers.map { ($0.node, $0.binding) }
            var nodes = Dictionary(uniqueKeysWithValues: try bindings.map { node, binding in
                guard let outcome = saved.outcomes[node] else { throw ClusterAssignmentStateError.invalidBinding }
                return (node, ProjectStatus.Node(binding: binding, operation: reservation.destinationOperation, outcome: outcome.status))
            })
            if reservation.retainsSource {
                let loss = reservation.loss
                nodes[loss.source] = ProjectStatus.Node(binding: loss.predecessor, operation: loss.previousOperation, outcome: .unreachable)
            }
            return ProjectStatus(operation: reservation.destinationOperation, operationKind: "up", inputs: saved.inputs, nodes: nodes)
        }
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
