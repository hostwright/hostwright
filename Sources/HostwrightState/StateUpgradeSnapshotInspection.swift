import Foundation

extension StateUpgradeService {
    package func matchesPublishedSnapshot(_ snapshot: StateUpgradeSnapshot) -> Bool {
        guard snapshot.databasePath == store.path else { return false }
        return (try? inspectSnapshotFile(store.path, expected: snapshot)) != nil
    }

    func inspectSnapshot(_ snapshotPath: String) throws -> StateUpgradeSnapshot {
        let fingerprint = try StateMaintenanceFileSupport.fingerprint(snapshotPath)
        let version = try compatibleVersionAndIntegrity(snapshotPath)
        return StateUpgradeSnapshot(
            databasePath: store.path,
            snapshotPath: snapshotPath,
            databaseSHA256: fingerprint.sha256,
            databaseBytes: fingerprint.bytes,
            stateSchemaVersion: version
        )
    }

    func inspectSnapshotFile(
        _ path: String,
        expected: StateUpgradeSnapshot
    ) throws -> StateUpgradeSnapshot {
        for suffix in ["-journal", "-wal", "-shm"] where StateMaintenanceFileSupport.exists(path + suffix) {
            throw StateMaintenanceError.recoveryFailed(
                "state upgrade snapshot at \(path) has forbidden SQLite sidecar \(suffix)"
            )
        }
        let fingerprint = try StateMaintenanceFileSupport.fingerprint(path)
        guard fingerprint.sha256 == expected.databaseSHA256,
              fingerprint.bytes == expected.databaseBytes else {
            throw StateMaintenanceError.recoveryFailed(
                "state upgrade snapshot digest or size no longer matches its record"
            )
        }
        let version = try compatibleVersionAndIntegrity(path)
        guard version == expected.stateSchemaVersion else {
            throw StateMaintenanceError.recoveryFailed(
                "state upgrade snapshot schema no longer matches its record"
            )
        }
        return StateUpgradeSnapshot(
            databasePath: expected.databasePath,
            snapshotPath: path,
            databaseSHA256: fingerprint.sha256,
            databaseBytes: fingerprint.bytes,
            stateSchemaVersion: version
        )
    }

    func compatibleVersionAndIntegrity(_ path: String) throws -> Int {
        let connection = try SQLiteConnection(
            path: path,
            createIfNeeded: false,
            readOnly: true,
            profile: .nonMutatingInspection
        )
        defer { try? connection.close() }
        let integrity = try connection.query("PRAGMA integrity_check(100)")
            .compactMap { $0.first ?? nil }
        guard integrity == ["ok"], try connection.query("PRAGMA foreign_key_check").isEmpty else {
            throw StateMaintenanceError.recoveryFailed(
                "state upgrade snapshot failed SQLite integrity or foreign-key verification"
            )
        }
        let version = try MigrationRunner().compatibleSchemaVersion(on: connection)
        try connection.close()
        return version
    }
}
