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

    package func projectStatus(project: UUID, authority: ClusterWorkerRemovalAuthority) throws -> ProjectStatus? {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try Self.projectStatus(project: project, authority: authority, on: connection)
            }
        }
    }

    static func projectStatus(project: UUID, authority: ClusterWorkerRemovalAuthority, on connection: SQLiteConnection) throws -> ProjectStatus? {
        try requireAuthority(authority, on: connection)
        guard let previous = try load(project: project, on: connection), previous.options.matchesStatusAuthority(authority) else { return nil }
        let teardown = try teardownEntryForStatus(previous, authority: authority, on: connection)
        let entry = teardown ?? previous
        let nodes = Dictionary(uniqueKeysWithValues: try entry.assignments.map { node, binding in
            guard let outcome = entry.outcomes[node] else { throw ClusterAssignmentStateError.invalidBinding }
            return (node, ProjectStatus.Node(binding: binding, operation: entry.operationUUID, outcome: outcome.status))
        })
        return ProjectStatus(operation: entry.operationUUID, operationKind: teardown == nil ? "up" : "down", inputs: entry.inputs, nodes: nodes)
    }
}
