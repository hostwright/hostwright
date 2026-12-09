import Foundation
import HostwrightCore
import HostwrightState

public struct DistributionStateSnapshotRecord: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let kind: String
    public let databasePath: String
    public let snapshotRelativePath: String
    public let databaseSHA256: String
    public let databaseBytes: UInt64
    public let stateSchemaVersion: Int
    public let ownerSnapshotPath: String?
    public let ownerUID: UInt32?

    public init(
        schemaVersion: Int = 1,
        databasePath: String,
        snapshotRelativePath: String,
        databaseSHA256: String,
        databaseBytes: UInt64,
        stateSchemaVersion: Int,
        ownerSnapshotPath: String? = nil,
        ownerUID: UInt32? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.kind = "distributionStateSnapshot"
        self.databasePath = databasePath
        self.snapshotRelativePath = snapshotRelativePath
        self.databaseSHA256 = databaseSHA256
        self.databaseBytes = databaseBytes
        self.stateSchemaVersion = stateSchemaVersion
        self.ownerSnapshotPath = ownerSnapshotPath
        self.ownerUID = ownerUID
    }

    func snapshot(prefix: URL) -> StateUpgradeSnapshot {
        StateUpgradeSnapshot(databasePath: databasePath,
            snapshotPath: ownerSnapshotPath ?? prefix.appendingPathComponent(snapshotRelativePath).path,
            databaseSHA256: databaseSHA256, databaseBytes: databaseBytes, stateSchemaVersion: stateSchemaVersion)
    }

    public func validate(transactionRelativePath: String) throws {
        let normalizedDatabase = try HostwrightLocalPathResolver.normalizedAbsolutePath(
            databasePath,
            role: "distribution state database"
        )
        if let ownerSnapshotPath {
            let normalized = try HostwrightLocalPathResolver.normalizedAbsolutePath(ownerSnapshotPath, role: "owner snapshot")
            let snapshot = URL(fileURLWithPath: ownerSnapshotPath)
            guard normalized == ownerSnapshotPath, ownerUID != nil, ownerUID != 0,
                  snapshot.lastPathComponent == "state.sqlite",
                  snapshot.deletingLastPathComponent().lastPathComponent == URL(fileURLWithPath: transactionRelativePath).lastPathComponent else {
                throw DistributionError.lifecycleFailed("owner snapshot does not match its root operation journal")
            }
        } else if ownerUID != nil { throw DistributionError.lifecycleFailed("owner snapshot binding is incomplete") }
        let expectedPrefix = transactionRelativePath + "/state/"
        guard schemaVersion == 1,
              kind == "distributionStateSnapshot",
              normalizedDatabase == databasePath,
              DistributionPathPolicy.isSafeRelativePath(snapshotRelativePath),
              snapshotRelativePath.hasPrefix(expectedPrefix),
              snapshotRelativePath == expectedPrefix + "state.sqlite",
              databaseSHA256.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil,
              databaseBytes > 0,
              (0...HostwrightContractVersions.stateSchema).contains(stateSchemaVersion) else {
            throw DistributionError.lifecycleFailed("state snapshot record is invalid or not transaction-bound")
        }
    }
}

struct DistributionMigrationRecovery: Codable, Equatable, Sendable {
    let snapshotSHA256: String
    let migratedRevision: StateUpgradeRevision
    let priorRevision: StateUpgradeRevision?
    let externalHead: AuditChainHeadAnchor?
    let activeKey: AuditSigningKeyDescriptor?

    static func migrate(
        service: StateUpgradeService,
        snapshot: StateUpgradeSnapshot?,
        operationID: String,
        recordBeforePublish: (Self) throws -> Void,
        keyStore: () throws -> any AuditSigningKeyStoring
    ) throws {
        guard let snapshot, (19..<MigrationRunner.latestSchemaVersion).contains(snapshot.stateSchemaVersion) else {
            _ = try service.migrateToLatest()
            return
        }
        try service.withExclusiveLifecycleFence {
            try service.verify(snapshot)
            guard let prior = try service.verifiedRevision(), prior.stateSchemaVersion == snapshot.stateSchemaVersion else {
                throw DistributionError.lifecycleFailed("live state schema differs from the migration snapshot")
            }
            let keys = try keyStore()
            let head = try keys.loadHead()
            let activeKey = try keys.configuredActiveKey()
            try Self.requireAudit(service, keys: keys, head: head, activeKey: activeKey)

            let stagedPath = Self.stageDatabase(snapshot)
            try DistributionFileSystem.createExclusiveDirectory(stagedPath.deletingLastPathComponent())
            defer { try? Self.clearMigrationStage(snapshot) }
            _ = try service.createVerifiedSnapshot(at: stagedPath.path)
            let staged = StateUpgradeService(store: SQLiteStateStore(path: stagedPath.path))
            _ = try staged.migrateToLatest()
            try Self.requireAudit(staged, keys: keys, head: head, activeKey: activeKey)
            guard let revision = try staged.verifiedRevision(removeSQLiteSidecars: true),
                  revision.stateSchemaVersion == MigrationRunner.latestSchemaVersion else {
                throw DistributionError.lifecycleFailed("migration produced no verifiable recovery revision")
            }
            let publication = StateUpgradeSnapshot(databasePath: service.store.path, snapshotPath: stagedPath.path,
                databaseSHA256: revision.databaseSHA256, databaseBytes: revision.databaseBytes,
                stateSchemaVersion: revision.stateSchemaVersion)
            try service.verify(publication)

            let recovery = Self(snapshotSHA256: snapshot.databaseSHA256, migratedRevision: revision,
                                priorRevision: prior, externalHead: head, activeKey: activeKey)
            try recordBeforePublish(recovery)
            guard try service.verifiedRevision() == prior else {
                throw DistributionError.lifecycleFailed("live state changed before migration publication")
            }
            try Self.requireAudit(service, keys: keys, head: head, activeKey: activeKey)
            _ = try service.restoreVerifiedSnapshot(publication, operationID: operationID)
            guard try service.verifiedRevision() == revision else {
                throw DistributionError.lifecycleFailed("published state differs from the prepared migration revision")
            }
            try Self.requireAudit(service, keys: keys, head: head, activeKey: activeKey)
            try Self.clearMigrationStage(snapshot)
        }
    }

    func validate(snapshotSHA256: String, schema: Int) throws {
        guard self.snapshotSHA256 == snapshotSHA256,
              (19..<MigrationRunner.latestSchemaVersion).contains(schema),
              migratedRevision.stateSchemaVersion == MigrationRunner.latestSchemaVersion,
              migratedRevision.databaseBytes > 0,
              migratedRevision.databaseSHA256.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil else {
            throw DistributionError.lifecycleFailed("migration recovery receipt differs from the preceding state snapshot")
        }
        if let priorRevision {
            guard priorRevision.stateSchemaVersion == schema, priorRevision.databaseBytes > 0,
                  priorRevision.databaseSHA256.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil else {
                throw DistributionError.lifecycleFailed("migration recovery receipt has an invalid prior revision")
            }
        }
    }

    func restore(service: StateUpgradeService, snapshot: StateUpgradeSnapshot, operationID: String,
                 keys: any AuditSigningKeyStoring, restoredRevision: StateUpgradeRevision? = nil) throws {
        try validate(snapshotSHA256: snapshot.databaseSHA256, schema: snapshot.stateSchemaVersion)
        try service.verify(snapshot)
        let matchesSnapshot = service.matchesPublishedSnapshot(snapshot)
        let current = matchesSnapshot ? nil : try service.verifiedRevision()
        try Self.requireAudit(service, keys: keys, head: externalHead, activeKey: activeKey)
        let matchesPrior = priorRevision.map { current == $0 } ?? false
        let matchesRestored = restoredRevision.map {
            current == $0 && $0.stateSchemaVersion == snapshot.stateSchemaVersion
        } ?? false
        if matchesSnapshot || matchesPrior || matchesRestored {
            try service.clearSnapshotPublicationStage(operationID: operationID)
        } else {
            guard current == migratedRevision else {
                throw DistributionError.lifecycleFailed("migrated state changed after the interrupted upgrade")
            }
            _ = try service.restoreVerifiedSnapshot(snapshot, operationID: operationID)
            try Self.requireAudit(service, keys: keys, head: externalHead, activeKey: activeKey)
        }
        try Self.clearMigrationStage(snapshot)
    }

    static func recoverUnpublishedMigration(service: StateUpgradeService, snapshot: StateUpgradeSnapshot,
                                            keys: any AuditSigningKeyStoring) throws {
        try service.verify(snapshot)
        guard (19..<MigrationRunner.latestSchemaVersion).contains(snapshot.stateSchemaVersion),
              try service.verifiedRevision()?.stateSchemaVersion == snapshot.stateSchemaVersion else {
            throw DistributionError.lifecycleFailed("migration recovery requires a durable publication receipt")
        }
        try Self.requireAudit(service, keys: keys, head: keys.loadHead(), activeKey: keys.configuredActiveKey())
        try Self.clearMigrationStage(snapshot)
    }

    private static func stageDatabase(_ snapshot: StateUpgradeSnapshot) -> URL {
        URL(fileURLWithPath: snapshot.snapshotPath).deletingLastPathComponent()
            .appendingPathComponent("migration-stage", isDirectory: true).appendingPathComponent("state.sqlite")
    }

    private static func clearMigrationStage(_ snapshot: StateUpgradeSnapshot) throws {
        let database = Self.stageDatabase(snapshot)
        let directory = database.deletingLastPathComponent()
        guard DistributionFileSystem.entryExists(directory) else { return }
        guard try DistributionFileSystem.isDirectoryNonSymlink(directory),
              try DistributionFileSystem.mode(of: directory) == 0o700 else {
            throw DistributionError.unsafePath("migration staging directory is not private")
        }
        let lock = try SQLiteStateStore(path: database.path).configuration.maintenancePaths().accessLockPath
        let lockName = URL(fileURLWithPath: lock).lastPathComponent
        let knownNames = Set(["", "-wal", "-shm", "-journal"].map { database.lastPathComponent + $0 }
            + ["", ".writer", ".lifecycle-mutation", ".service"].map { lockName + $0 })
        for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) {
            guard knownNames.contains(name),
                  try DistributionFileSystem.isRegularNonSymlink(directory.appendingPathComponent(name)) else {
                throw DistributionError.unsafePath("migration staging directory contains an unmanaged entry: \(name)")
            }
        }
        try FileManager.default.removeItem(at: directory)
    }

    private static func requireAudit(_ service: StateUpgradeService, keys: any AuditSigningKeyStoring,
                                     head: AuditChainHeadAnchor?, activeKey: AuditSigningKeyDescriptor?) throws {
        let report = TamperEvidentAuditTrail(store: service.store, keyStore: keys).verify(compatibleMigrationSchema: true)
        guard report.health == .healthy, report.externalHead == head, try keys.loadHead() == head,
              try keys.configuredActiveKey() == activeKey else {
            throw DistributionError.lifecycleFailed("upgrade recovery requires the unchanged external audit authority")
        }
    }
}
