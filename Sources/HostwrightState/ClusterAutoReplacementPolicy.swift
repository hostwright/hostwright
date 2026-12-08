package struct ClusterAutoReplacementPolicy: Sendable {
    private let store: SQLiteStateStore

    package init(store: SQLiteStateStore) { self.store = store }

    package func enabled(authority: ClusterWorkerRemovalAuthority) throws -> Bool {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try Self.enabled(authority: authority, on: connection)
            }
        }
    }

    package func setEnabled(
        _ enabled: Bool, authority: ClusterWorkerRemovalAuthority, subject: String, generation: Int
    ) throws {
        try store.withValidatedConnection { connection in
            try connection.transaction {
                guard try ClusterWorkerRemovalRepository.controlAuthority(connection) == authority else {
                    throw ClusterAssignmentStateError.invalidAuthority
                }
                try ClusterInitialUpJournal.requireCurrentOperator(subject, generation: generation, on: connection)
                try connection.run(
                    "UPDATE cluster_identity SET auto_replacement = ? WHERE singleton = 1", bindings: [.bool(enabled)]
                )
            }
        }
    }

    static func enabled(authority: ClusterWorkerRemovalAuthority, on connection: SQLiteConnection) throws -> Bool {
        guard try ClusterWorkerRemovalRepository.controlAuthority(connection) == authority else {
            throw ClusterAssignmentStateError.invalidAuthority
        }
        let rows = try connection.query("SELECT auto_replacement FROM cluster_identity WHERE singleton = 1")
        guard rows == [["0"]] || rows == [["1"]] else {
            throw ClusterAssignmentStateError.invalidAuthority
        }
        return rows == [["1"]]
    }
}
