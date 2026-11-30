import Foundation
import HostwrightCore
import HostwrightControlPlane
import HostwrightRuntime

public struct SchemaMigration: Equatable, Sendable {
    public let version: Int
    public let description: String
    public let checksum: String
    public let legacyChecksums: [String]
    public let implementationRevision: String?
    let statements: [String]
    let finalizationStatements: [String]

    public init(
        version: Int,
        description: String,
        legacyChecksums: [String] = [],
        implementationRevision: String? = nil,
        statements: [String],
        finalizationStatements: [String] = []
    ) {
        self.version = version
        self.description = description
        self.implementationRevision = implementationRevision
        var checksumInputs = statements + finalizationStatements
        if let implementationRevision {
            checksumInputs.append("hostwright:migration-implementation:\(implementationRevision)")
        }
        self.checksum = Self.computeChecksum(
            version: version,
            description: description,
            statements: checksumInputs
        )
        self.legacyChecksums = legacyChecksums
        self.statements = statements
        self.finalizationStatements = finalizationStatements
    }

    public init(
        version: Int,
        description: String,
        checksum: String,
        legacyChecksums: [String] = [],
        implementationRevision: String? = nil,
        statements: [String],
        finalizationStatements: [String] = []
    ) {
        self.version = version
        self.description = description
        self.checksum = checksum
        self.legacyChecksums = legacyChecksums
        self.implementationRevision = implementationRevision
        self.statements = statements
        self.finalizationStatements = finalizationStatements
    }

    func accepts(recordedChecksum: String) -> Bool {
        recordedChecksum == checksum || legacyChecksums.contains(recordedChecksum)
    }

    private static func computeChecksum(version: Int, description: String, statements: [String]) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        let input = ([String(version), description] + statements).joined(separator: "\u{1f}")
        for byte in input.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return "fnv1a64:\(String(hash, radix: 16))"
    }
}

public struct MigrationRunner: Sendable {
    public static let latestSchemaVersion =
        HostwrightContractVersions.stateSchema
    static let applicationID = 0x48575254
    static let legacyV24AcceleratorChecksum = "fnv1a64:147eba7ebe350e07"

    public init() {}

    public func apply(to store: SQLiteStateStore) throws {
        try store.withConnection { connection in
            try apply(on: connection, throughVersion: Self.latestSchemaVersion)
        }
    }

    func apply(to store: SQLiteStateStore, throughVersion: Int) throws {
        try store.withConnection { connection in
            try apply(on: connection, throughVersion: throughVersion)
        }
    }

    public func appliedVersions(in store: SQLiteStateStore) throws -> [Int] {
        try store.withConnection(createIfNeeded: false, readOnly: true) { connection in
            guard try migrationTableExists(on: connection) else {
                return []
            }
            let applied = try appliedMigrations(on: connection)
            try validateCompatibility(applied, requireLatest: false)
            return applied.keys.sorted()
        }
    }

    public func validateAppliedSchema(in store: SQLiteStateStore) throws {
        try store.withConnection(createIfNeeded: false, readOnly: true) { connection in
            try validateAppliedSchema(on: connection)
        }
    }

    public func compatibleSchemaVersion(in store: SQLiteStateStore) throws -> Int {
        try store.withConnection(createIfNeeded: false, readOnly: true) { connection in
            try compatibleSchemaVersion(on: connection)
        }
    }

    func compatibleSchemaVersion(on connection: SQLiteConnection) throws -> Int {
        try validateApplicationIdentity(on: connection, allowUnclaimed: true)
        try ensureDatabaseIsMigratable(on: connection)
        guard try migrationTableExists(on: connection) else { return 0 }
        let applied = try appliedMigrations(on: connection)
        try validateCompatibility(applied, requireLatest: false)
        return applied.keys.max() ?? 0
    }

    func apply(on connection: SQLiteConnection) throws {
        try apply(on: connection, throughVersion: Self.latestSchemaVersion)
    }

    func apply(on connection: SQLiteConnection, throughVersion: Int) throws {
        precondition((1...Self.latestSchemaVersion).contains(throughVersion))
        try connection.transaction {
            try validateApplicationIdentity(on: connection, allowUnclaimed: true)
            try ensureDatabaseIsMigratable(on: connection)
            let applied = try appliedMigrations(on: connection)
            try validateCompatibility(applied, requireLatest: false)
            try connection.execute("PRAGMA application_id = \(Self.applicationID)")

            for migration in Self.migrations where migration.version <= throughVersion {
                if let checksum = applied[migration.version] {
                    if !migration.accepts(recordedChecksum: checksum) {
                        throw StateStoreError.migrationFailed(
                            version: migration.version,
                            message: "Recorded checksum \(checksum) does not match expected checksum \(migration.checksum)."
                        )
                    }
                    if migration.version == 24,
                       checksum == Self.legacyV24AcceleratorChecksum {
                        try upgradeLegacyV24AcceleratorTables(
                            on: connection,
                            migration: migration
                        )
                        try connection.run(
                            "UPDATE schema_migrations SET checksum = ? WHERE version = 24",
                            bindings: [.text(migration.checksum)]
                        )
                    }
                    if migration.version == 7, checksum != migration.checksum {
                        try backfillV7ProviderBindings(on: connection)
                        try connection.run(
                            "UPDATE schema_migrations SET checksum = ? WHERE version = 7",
                            bindings: [.text(migration.checksum)]
                        )
                    }
                    continue
                }

                for statement in migration.statements {
                    try connection.execute(statement)
                }

                if migration.version == 7 {
                    try backfillV7IdentityAndFencing(on: connection)
                }

                if migration.version == 20 { try backfillV20RBACDefaults(on: connection) }
                try ClusterStateSchema.backfillRoleDefaults(on: connection, migrationVersion: migration.version)

                for statement in migration.finalizationStatements {
                    try connection.execute(statement)
                }

                try connection.run(
                    """
                    INSERT INTO schema_migrations (version, description, checksum, applied_at)
                    VALUES (?, ?, ?, datetime('now'))
                    """,
                    bindings: [
                        .int(migration.version),
                        .text(migration.description),
                        .text(migration.checksum)
                    ]
                )
            }
            try validateApplicationIdentity(on: connection, allowUnclaimed: false)
        }
    }

    func validateMigrationLedger(on connection: SQLiteConnection) throws {
        try validateApplicationIdentity(on: connection, allowUnclaimed: true)
        guard try migrationTableExists(on: connection) else {
            throw StateStoreError.incompatibleSchema(
                foundVersion: nil,
                latestSupported: Self.latestSchemaVersion,
                message: "The Hostwright schema_migrations ledger is missing."
            )
        }
        let applied = try appliedMigrations(on: connection)
        guard !applied.isEmpty else {
            throw StateStoreError.incompatibleSchema(
                foundVersion: 0,
                latestSupported: Self.latestSchemaVersion,
                message: "The Hostwright schema_migrations ledger contains no applied migration."
            )
        }
        try validateCompatibility(applied, requireLatest: false)
    }

    private func ensureDatabaseIsMigratable(on connection: SQLiteConnection) throws {
        if try migrationTableExists(on: connection) {
            return
        }

        let existingTables = try userTables(on: connection)
        guard existingTables.isEmpty else {
            throw StateStoreError.incompatibleSchema(
                foundVersion: nil,
                latestSupported: Self.latestSchemaVersion,
                message: "Database has existing non-Hostwright tables without schema_migrations: \(existingTables.joined(separator: ", ")). Refusing implicit migration."
            )
        }

        try ensureMigrationTable(on: connection)
    }

    private func backfillV7IdentityAndFencing(on connection: SQLiteConnection) throws {
        let projects = try connection.query("SELECT id FROM projects WHERE resource_uuid IS NULL OR resource_uuid = ''")
        for row in projects {
            guard let identifier = row.first ?? nil else {
                throw StateStoreError.migrationFailed(version: 7, message: "Could not backfill project resource UUID from a missing identifier.")
            }
            try connection.run(
                "UPDATE projects SET resource_uuid = ? WHERE id = ?",
                bindings: [
                    .text(HostwrightResourceUUID.legacy(kind: "project", identifier: identifier)),
                    .text(identifier)
                ]
            )
        }

        try backfillV7ProviderBindings(on: connection)

        let desiredServices = try connection.query(
            "SELECT id, project_id, service_name FROM desired_services WHERE resource_uuid IS NULL OR resource_uuid = ''"
        )
        for row in desiredServices {
            guard row.count == 3,
                  let identifier = row[0],
                  let projectID = row[1],
                  let serviceName = row[2] else {
                throw StateStoreError.migrationFailed(version: 7, message: "Could not backfill desired service resource UUID from an incomplete identity.")
            }
            try connection.run(
                "UPDATE desired_services SET resource_uuid = ? WHERE id = ?",
                bindings: [
                    .text(HostwrightResourceUUID.legacy(kind: "service", identifier: "\(projectID):\(serviceName)")),
                    .text(identifier)
                ]
            )
        }

        let ownershipRows = try connection.query(
            "SELECT id, project_id, service_name FROM ownership_records WHERE resource_uuid IS NULL OR resource_uuid = '' ORDER BY id"
        )
        var ownershipIdentityCounts: [String: Int] = [:]
        for row in ownershipRows {
            guard row.count == 3, let projectID = row[1], let serviceName = row[2] else {
                continue
            }
            ownershipIdentityCounts["\(projectID)\u{1f}\(serviceName)", default: 0] += 1
        }
        for row in ownershipRows {
            guard row.count == 3, let identifier = row[0] else {
                throw StateStoreError.migrationFailed(version: 7, message: "Could not backfill ownership resource UUID from a missing identifier.")
            }
            var resourceUUID = HostwrightResourceUUID.legacy(kind: "ownership", identifier: identifier)
            if let projectID = row[1], let serviceName = row[2] {
                let identityKey = "\(projectID)\u{1f}\(serviceName)"
                if ownershipIdentityCounts[identityKey] == 1,
                   let desiredUUID = try connection.query(
                    """
                    SELECT resource_uuid
                    FROM desired_services
                    WHERE project_id = ? AND service_name = ? AND resource_uuid IS NOT NULL AND resource_uuid != ''
                    ORDER BY desired_generation DESC, rowid DESC
                    LIMIT 1
                    """,
                    bindings: [.text(projectID), .text(serviceName)]
                   ).first?.first ?? nil {
                    resourceUUID = desiredUUID
                }
            }
            try connection.run(
                "UPDATE ownership_records SET resource_uuid = ? WHERE id = ?",
                bindings: [.text(resourceUUID), .text(identifier)]
            )
        }

        try connection.execute(
            """
            UPDATE desired_services
            SET mutation_provider = (
                SELECT projects.mutation_provider
                FROM projects
                WHERE projects.id = desired_services.project_id
            )
            WHERE mutation_provider IS NULL
            """
        )

        let ownershipFences = try connection.query("SELECT id FROM ownership_records WHERE fencing_token = ''")
        for row in ownershipFences {
            guard let identifier = row.first ?? nil else {
                throw StateStoreError.migrationFailed(version: 7, message: "Could not backfill ownership fencing from a missing identifier.")
            }
            try connection.run(
                "UPDATE ownership_records SET fencing_token = ? WHERE id = ?",
                bindings: [
                    .text(HostwrightResourceUUID.legacy(kind: "ownership-fence", identifier: identifier)),
                    .text(identifier)
                ]
            )
        }

        try connection.execute(
            """
            UPDATE ownership_records
            SET project_resource_uuid = (
                    SELECT projects.resource_uuid FROM projects WHERE projects.id = ownership_records.project_id
                ),
                project_generation = MAX(1, COALESCE((
                    SELECT MAX(desired_services.desired_generation)
                    FROM desired_services
                    WHERE desired_services.project_id = ownership_records.project_id
                ), 1)),
                provider_generation = MAX(1, COALESCE((
                    SELECT projects.provider_generation FROM projects WHERE projects.id = ownership_records.project_id
                ), 1))
            """
        )

        let groups = try connection.query("SELECT id FROM operation_groups WHERE fencing_token = ''")
        for row in groups {
            guard let identifier = row.first ?? nil else {
                throw StateStoreError.migrationFailed(version: 7, message: "Could not backfill operation fencing from a missing identifier.")
            }
            try connection.run(
                "UPDATE operation_groups SET fencing_token = ? WHERE id = ?",
                bindings: [
                    .text(HostwrightResourceUUID.legacy(kind: "operation-fence", identifier: identifier)),
                    .text(identifier)
                ]
            )
        }
    }

    private func backfillV7ProviderBindings(on connection: SQLiteConnection) throws {
        let rows = try connection.query(
            """
            SELECT project_id, runtime_adapter
            FROM ownership_records
            WHERE project_id IS NOT NULL
            ORDER BY project_id, runtime_adapter, id
            """
        )
        var providersByProject: [String: Set<RuntimeProviderID>] = [:]
        for row in rows {
            guard row.count == 2,
                  let projectID = row[0],
                  !projectID.isEmpty,
                  let runtimeAdapter = row[1],
                  let providerID = RuntimeProviderBinding.stableID(for: runtimeAdapter) else {
                let projectID = row.first.flatMap { $0 } ?? "unknown"
                let runtimeAdapter = row.count > 1 ? row[1] ?? "unknown" : "unknown"
                throw StateStoreError.migrationFailed(
                    version: 7,
                    message: "Could not derive a stable runtime provider for project \(projectID) from ownership adapter \(runtimeAdapter)."
                )
            }
            providersByProject[projectID, default: []].insert(providerID)
        }

        for projectID in providersByProject.keys.sorted() {
            let providers = providersByProject[projectID, default: []]
            guard providers.count == 1, let providerID = providers.first else {
                let values = providers.map(\.rawValue).sorted().joined(separator: ", ")
                throw StateStoreError.migrationFailed(
                    version: 7,
                    message: "Project \(projectID) has conflicting runtime providers: \(values)."
                )
            }
            try connection.run(
                """
                UPDATE projects
                SET mutation_provider = ?, provider_generation = MAX(1, provider_generation)
                WHERE id = ?
                """,
                bindings: [.text(providerID.rawValue), .text(projectID)]
            )
        }
    }

    private func backfillV20RBACDefaults(on connection: SQLiteConnection) throws {
        let candidates = try connection.query(
            """
            SELECT subject_id
            FROM peer_identities
            WHERE revoked_at IS NULL AND subject_id = declared_by_subject_id
            ORDER BY julianday(declared_at), subject_id
            """
        ).compactMap { $0.first ?? nil }
        guard candidates.count <= 1 else {
            throw StateStoreError.migrationFailed(
                version: 20,
                message: "RBAC bootstrap found multiple active self-declared installing subjects."
            )
        }
        let timestamp = try connection.query(
            "SELECT strftime('%Y-%m-%dT%H:%M:%SZ', 'now')"
        ).first?.first ?? nil
        guard let timestamp else {
            throw StateStoreError.migrationFailed(
                version: 20,
                message: "RBAC bootstrap could not obtain a canonical timestamp."
            )
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        for role in DefaultRole.allCases {
            let rules = Self.expandedDefaultRules(for: role)
            let encoded = try encoder.encode(rules)
            guard let canonicalRules = String(data: encoded, encoding: .utf8) else {
                throw StateStoreError.migrationFailed(
                    version: 20,
                    message: "RBAC default role rules were not UTF-8."
                )
            }
            try connection.run(
                """
                INSERT INTO rbac_roles (
                    role_id, built_in, rules_json, generation, created_by_subject_id,
                    created_at, updated_at
                ) VALUES (?, 1, ?, 1, NULL, ?, ?)
                """,
                bindings: [
                    .text(role.rawValue), .text(canonicalRules), .text(timestamp), .text(timestamp)
                ]
            )
        }
        if let installingSubject = candidates.first {
            try connection.run(
                """
                INSERT INTO rbac_bindings (
                    binding_id, subject_id, role_id, scope_kind, scope_identifier,
                    created_by_subject_id, generation, created_at, updated_at
                ) VALUES ('bootstrap-owner', ?, 'owner', 'global', NULL, ?, 1, ?, ?)
                """,
                bindings: [
                    .text(installingSubject), .text(installingSubject), .text(timestamp),
                    .text(timestamp)
                ]
            )
        }
    }

    private static func expandedDefaultRules(for role: DefaultRole) -> [RBACRule] {
        let order: [DefaultRole]
        switch role {
        case .viewer: order = [.viewer]
        case .operator: order = [.viewer, .operator]
        case .maintainer: order = [.viewer, .operator, .maintainer]
        case .securityAdmin: order = [.securityAdmin]
        case .owner: order = [.owner]
        }
        return order.compactMap { included in
            guard let permission = DefaultRolePolicy.matrix.first(where: { $0.role == included })
            else { return nil }
            return RBACRule(
                identifier: "builtin.\(role.rawValue).\(included.rawValue).allow",
                effect: .allow,
                resources: permission.resources.sorted { $0.rawValue < $1.rawValue },
                verbs: permission.verbs.sorted { $0.rawValue < $1.rawValue },
                scope: RBACScope(kind: .global)
            )
        }.sorted { $0.identifier < $1.identifier }
    }

    func validateAppliedSchema(on connection: SQLiteConnection) throws {
        try validateApplicationIdentity(on: connection, allowUnclaimed: true)
        guard try migrationTableExists(on: connection) else {
            let existingTables = try userTables(on: connection)
            if existingTables.isEmpty {
                throw StateStoreError.incompatibleSchema(
                    foundVersion: 0,
                    latestSupported: Self.latestSchemaVersion,
                    message: "State database has not been migrated. Run the explicit migration path before reading or writing state."
                )
            }

            throw StateStoreError.incompatibleSchema(
                foundVersion: nil,
                latestSupported: Self.latestSchemaVersion,
                message: "Database has existing non-Hostwright tables without schema_migrations: \(existingTables.joined(separator: ", "))."
            )
        }

        let applied = try appliedMigrations(on: connection)
        try validateCompatibility(applied, requireLatest: true)
        if applied[24] == Self.legacyV24AcceleratorChecksum {
            throw StateStoreError.incompatibleSchema(
                foundVersion: 24,
                latestSupported: Self.latestSchemaVersion,
                message: "Schema v24 predates the durable accelerator replay table upgrade; run the explicit migration path before reading or writing state."
            )
        }
    }

    private func upgradeLegacyV24AcceleratorTables(
        on connection: SQLiteConnection,
        migration: SchemaMigration
    ) throws {
        let legacyStatements = Self.legacyV24AcceleratorStatements()
        guard legacyStatements.count == 6,
              migration.statements.count == 6 else {
            throw StateStoreError.migrationFailed(
                version: 24,
                message: "The v24 accelerator migration definition is incomplete."
            )
        }

        for (table, expectedSQL) in [
            ("accelerator_state_journal", legacyStatements[0]),
            ("accelerator_state_current", legacyStatements[1])
        ] {
            let rows = try connection.query(
                "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = ?",
                bindings: [.text(table)]
            )
            guard let actualSQL = rows.first?.first ?? nil,
                  Self.normalizedSchemaSQL(actualSQL) == Self.normalizedSchemaSQL(expectedSQL) else {
                throw StateStoreError.migrationFailed(
                    version: 24,
                    message: "The recorded v24 accelerator table \(table) is not the recognized pre-replay schema."
                )
            }
        }

        let indexNames = [
            "accelerator_state_journal_type_id_idx",
            "accelerator_state_current_record_scope_idx",
            "accelerator_state_current_generation_idx",
            "accelerator_state_current_record_idx"
        ]
        for indexName in indexNames {
            try connection.execute("DROP INDEX IF EXISTS \(indexName)")
        }

        let legacyJournal = "accelerator_state_journal_v24_legacy"
        let legacyCurrent = "accelerator_state_current_v24_legacy"
        try connection.execute(
            "ALTER TABLE accelerator_state_journal RENAME TO \(legacyJournal)"
        )
        try connection.execute(
            "ALTER TABLE accelerator_state_current RENAME TO \(legacyCurrent)"
        )
        for statement in migration.statements {
            try connection.execute(statement)
        }

        let journalColumns = "id, timestamp, severity, type, source, project_id, service_name, runtime_adapter, message, payload_json_redacted"
        try connection.execute(
            "INSERT INTO accelerator_state_journal (\(journalColumns)) SELECT \(journalColumns) FROM \(legacyJournal)"
        )
        let currentColumns = journalColumns + ", record_id, generation"
        try connection.execute(
            "INSERT INTO accelerator_state_current (\(currentColumns)) SELECT \(currentColumns) FROM \(legacyCurrent)"
        )

        func rowCount(_ sql: String) throws -> Int {
            guard let value = try connection.query(sql).first?.first ?? nil,
                  let count = Int(value) else {
                return -1
            }
            return count
        }
        let oldJournalCount = try rowCount(
            "SELECT COUNT(*) FROM \(legacyJournal)"
        )
        let newJournalCount = try rowCount(
            "SELECT COUNT(*) FROM accelerator_state_journal"
        )
        let oldCurrentCount = try rowCount(
            "SELECT COUNT(*) FROM \(legacyCurrent)"
        )
        let newCurrentCount = try rowCount(
            "SELECT COUNT(*) FROM accelerator_state_current"
        )
        guard oldJournalCount >= 0,
              oldJournalCount == newJournalCount,
              oldCurrentCount >= 0,
              oldCurrentCount == newCurrentCount else {
            throw StateStoreError.migrationFailed(
                version: 24,
                message: "The v24 accelerator replay-table upgrade did not preserve row counts."
            )
        }

        try connection.execute("DROP TABLE \(legacyJournal)")
        try connection.execute("DROP TABLE \(legacyCurrent)")
    }

    static func legacyV24AcceleratorStatements() -> [String] {
        guard let migration = migrations.first(where: { $0.version == 24 }) else {
            return []
        }
        return migration.statements.map { statement in
            statement.replacingOccurrences(
                of: ",\n        'accelerator.state.xpc-replay'",
                with: ""
            )
        }
    }

    private static func normalizedSchemaSQL(_ value: String) -> String {
        value
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .lowercased()
    }

    func applicationIdentity(on connection: SQLiteConnection) throws -> Int {
        guard let value = try connection.query("PRAGMA application_id").first?.first ?? nil,
              let applicationID = Int(value) else {
            throw StateStoreError.incompatibleSchema(
                foundVersion: nil,
                latestSupported: Self.latestSchemaVersion,
                message: "SQLite application ownership identity could not be read."
            )
        }
        return applicationID
    }

    private func validateApplicationIdentity(
        on connection: SQLiteConnection,
        allowUnclaimed: Bool
    ) throws {
        let applicationID = try applicationIdentity(on: connection)
        guard applicationID == Self.applicationID || (allowUnclaimed && applicationID == 0) else {
            throw StateStoreError.incompatibleSchema(
                foundVersion: nil,
                latestSupported: Self.latestSchemaVersion,
                message: "SQLite application_id \(applicationID) is not owned by Hostwright; refusing to read, claim, or mutate it."
            )
        }
    }

    private func ensureMigrationTable(on connection: SQLiteConnection) throws {
        try connection.execute(
            """
            CREATE TABLE IF NOT EXISTS schema_migrations (
                version INTEGER PRIMARY KEY,
                description TEXT NOT NULL,
                checksum TEXT NOT NULL,
                applied_at TEXT NOT NULL
            )
            """
        )
    }

    private func migrationTableExists(on connection: SQLiteConnection) throws -> Bool {
        let rows = try connection.query(
            """
            SELECT name
            FROM sqlite_master
            WHERE type = 'table' AND name = 'schema_migrations'
            """
        )
        return !rows.isEmpty
    }

    private func userTables(on connection: SQLiteConnection) throws -> [String] {
        let rows = try connection.query(
            """
            SELECT name
            FROM sqlite_master
            WHERE type = 'table'
              AND name NOT LIKE 'sqlite_%'
            ORDER BY name ASC
            """
        )
        return rows.compactMap { $0.first ?? nil }
    }

    private func appliedMigrations(on connection: SQLiteConnection) throws -> [Int: String] {
        let rows = try connection.query(
            """
            SELECT version, checksum
            FROM schema_migrations
            ORDER BY version ASC
            """
        )

        var applied: [Int: String] = [:]
        for row in rows {
            guard row.count == 2,
                  let versionText = row[0],
                  let version = Int(versionText),
                  let checksum = row[1]
            else {
                throw StateStoreError.migrationFailed(version: 0, message: "Could not read migration table.")
            }
            applied[version] = checksum
        }
        return applied
    }

    private func validateCompatibility(_ applied: [Int: String], requireLatest: Bool) throws {
        let knownMigrations = Dictionary(uniqueKeysWithValues: Self.migrations.map { ($0.version, $0) })

        for (version, checksum) in applied.sorted(by: { $0.key < $1.key }) {
            guard let migration = knownMigrations[version] else {
                if version > Self.latestSchemaVersion {
                    throw StateStoreError.incompatibleSchema(
                        foundVersion: version,
                        latestSupported: Self.latestSchemaVersion,
                        message: "Database was migrated by a newer Hostwright release. Upgrade this binary before opening it."
                    )
                }

                throw StateStoreError.incompatibleSchema(
                    foundVersion: version,
                    latestSupported: Self.latestSchemaVersion,
                    message: "Database records an unknown migration version."
                )
            }

            if !migration.accepts(recordedChecksum: checksum) {
                throw StateStoreError.migrationFailed(
                    version: version,
                    message: "Recorded checksum \(checksum) does not match expected checksum \(migration.checksum)."
                )
            }
        }

        if let highestAppliedVersion = applied.keys.max() {
            let missingVersions = (1...highestAppliedVersion).filter { applied[$0] == nil }
            if !missingVersions.isEmpty {
                let missing = missingVersions.map(String.init).joined(separator: ", ")
                throw StateStoreError.incompatibleSchema(
                    foundVersion: highestAppliedVersion,
                    latestSupported: Self.latestSchemaVersion,
                    message: "Database has a non-contiguous Hostwright migration history. Missing applied version(s): \(missing). Refusing to infer or replay out-of-order migrations."
                )
            }
        }

        if requireLatest, (applied.keys.max() ?? 0) < Self.latestSchemaVersion {
            throw StateStoreError.incompatibleSchema(
                foundVersion: applied.keys.max() ?? 0,
                latestSupported: Self.latestSchemaVersion,
                message: "State database requires an explicit migration before this Hostwright release can read or write it."
            )
        }
    }

    private static let migrations: [SchemaMigration] = [
        SchemaMigration(
            version: 1,
            description: "Initial Hostwright state ledger schema",
            legacyChecksums: ["state-ledger-v1"],
            statements: [
                """
                CREATE TABLE IF NOT EXISTS projects (
                    id TEXT PRIMARY KEY,
                    name TEXT NOT NULL UNIQUE,
                    manifest_path TEXT,
                    manifest_hash TEXT NOT NULL,
                    created_at TEXT NOT NULL,
                    updated_at TEXT NOT NULL
                )
                """,
                """
                CREATE TABLE IF NOT EXISTS desired_services (
                    id TEXT PRIMARY KEY,
                    project_id TEXT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
                    service_name TEXT NOT NULL,
                    image TEXT NOT NULL,
                    command_json TEXT NOT NULL,
                    ports_json TEXT NOT NULL,
                    mounts_json TEXT NOT NULL,
                    env_json_redacted TEXT NOT NULL,
                    manifest_hash TEXT NOT NULL,
                    desired_generation INTEGER NOT NULL,
                    created_at TEXT NOT NULL,
                    updated_at TEXT NOT NULL,
                    UNIQUE(project_id, service_name, desired_generation)
                )
                """,
                """
                CREATE TABLE IF NOT EXISTS observed_runtime_snapshots (
                    id TEXT PRIMARY KEY,
                    project_id TEXT REFERENCES projects(id) ON DELETE SET NULL,
                    runtime_adapter TEXT NOT NULL,
                    runtime_name TEXT NOT NULL,
                    runtime_version TEXT,
                    observed_at TEXT NOT NULL,
                    parser_version TEXT NOT NULL,
                    raw_output_hash TEXT,
                    redacted_summary TEXT NOT NULL,
                    capabilities_json TEXT NOT NULL
                )
                """,
                """
                CREATE TABLE IF NOT EXISTS observed_services (
                    id TEXT PRIMARY KEY,
                    snapshot_id TEXT NOT NULL REFERENCES observed_runtime_snapshots(id) ON DELETE CASCADE,
                    project_name TEXT NOT NULL,
                    service_name TEXT NOT NULL,
                    instance_name TEXT,
                    image TEXT,
                    lifecycle_state TEXT NOT NULL,
                    health_state TEXT NOT NULL,
                    ports_json TEXT NOT NULL,
                    mounts_json TEXT NOT NULL,
                    runtime_identifiers_json TEXT NOT NULL
                )
                """,
                """
                CREATE TABLE IF NOT EXISTS event_ledger (
                    id TEXT PRIMARY KEY,
                    timestamp TEXT NOT NULL,
                    severity TEXT NOT NULL,
                    type TEXT NOT NULL,
                    source TEXT NOT NULL,
                    project_id TEXT REFERENCES projects(id) ON DELETE SET NULL,
                    service_name TEXT,
                    runtime_adapter TEXT,
                    message TEXT NOT NULL,
                    payload_json_redacted TEXT NOT NULL
                )
                """,
                """
                CREATE TABLE IF NOT EXISTS operation_ledger (
                    id TEXT PRIMARY KEY,
                    created_at TEXT NOT NULL,
                    updated_at TEXT NOT NULL,
                    planned_action_type TEXT NOT NULL,
                    project_id TEXT REFERENCES projects(id) ON DELETE SET NULL,
                    service_name TEXT,
                    status TEXT NOT NULL,
                    idempotency_key TEXT NOT NULL,
                    plan_hash TEXT NOT NULL,
                    payload_json_redacted TEXT NOT NULL
                )
                """,
                """
                CREATE TABLE IF NOT EXISTS ownership_records (
                    id TEXT PRIMARY KEY,
                    resource_identifier TEXT NOT NULL,
                    resource_type TEXT NOT NULL,
                    project_id TEXT REFERENCES projects(id) ON DELETE SET NULL,
                    service_name TEXT,
                    runtime_adapter TEXT NOT NULL,
                    created_at TEXT NOT NULL,
                    observed_at TEXT NOT NULL,
                    cleanup_eligible INTEGER NOT NULL DEFAULT 0,
                    metadata_json_redacted TEXT NOT NULL,
                    UNIQUE(resource_identifier, runtime_adapter)
                )
                """,
                "CREATE INDEX IF NOT EXISTS desired_services_project_idx ON desired_services(project_id)",
                "CREATE INDEX IF NOT EXISTS observed_services_snapshot_idx ON observed_services(snapshot_id)",
                "CREATE INDEX IF NOT EXISTS event_ledger_timestamp_idx ON event_ledger(timestamp)",
                "CREATE INDEX IF NOT EXISTS operation_ledger_project_idx ON operation_ledger(project_id)",
                "CREATE INDEX IF NOT EXISTS ownership_records_project_idx ON ownership_records(project_id)"
            ]
        ),
        SchemaMigration(
            version: 2,
            description: "Health results and restart policy state",
            statements: [
                """
                CREATE TABLE IF NOT EXISTS health_check_results (
                    id TEXT PRIMARY KEY,
                    project_id TEXT REFERENCES projects(id) ON DELETE SET NULL,
                    service_name TEXT NOT NULL,
                    checked_at TEXT NOT NULL,
                    status TEXT NOT NULL,
                    exit_status INTEGER,
                    timed_out INTEGER NOT NULL DEFAULT 0,
                    command_json_redacted TEXT NOT NULL,
                    stdout_redacted TEXT NOT NULL,
                    stderr_redacted TEXT NOT NULL,
                    metadata_json_redacted TEXT NOT NULL
                )
                """,
                """
                CREATE TABLE IF NOT EXISTS restart_policy_state (
                    id TEXT PRIMARY KEY,
                    project_id TEXT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
                    service_name TEXT NOT NULL,
                    policy TEXT NOT NULL,
                    status TEXT NOT NULL,
                    attempt_count INTEGER NOT NULL,
                    max_attempts INTEGER NOT NULL,
                    backoff_seconds INTEGER NOT NULL,
                    backoff_until TEXT,
                    last_failure_at TEXT,
                    updated_at TEXT NOT NULL,
                    metadata_json_redacted TEXT NOT NULL,
                    UNIQUE(project_id, service_name)
                )
                """,
                "CREATE INDEX IF NOT EXISTS health_check_results_project_idx ON health_check_results(project_id, service_name)",
                "CREATE INDEX IF NOT EXISTS health_check_results_checked_at_idx ON health_check_results(checked_at)",
                "CREATE INDEX IF NOT EXISTS restart_policy_state_project_idx ON restart_policy_state(project_id, service_name)"
            ]
        ),
        SchemaMigration(
            version: 3,
            description: "Managed restart recovery records",
            statements: [
                """
                CREATE TABLE IF NOT EXISTS restart_recovery_records (
                    id TEXT PRIMARY KEY,
                    operation_id TEXT NOT NULL,
                    project_id TEXT REFERENCES projects(id) ON DELETE SET NULL,
                    service_name TEXT NOT NULL,
                    resource_identifier TEXT NOT NULL,
                    plan_hash TEXT NOT NULL,
                    status TEXT NOT NULL,
                    completed_steps_json_redacted TEXT NOT NULL,
                    manual_recovery_hint_redacted TEXT NOT NULL,
                    created_at TEXT NOT NULL,
                    updated_at TEXT NOT NULL,
                    metadata_json_redacted TEXT NOT NULL
                )
                """,
                "CREATE INDEX IF NOT EXISTS restart_recovery_operation_idx ON restart_recovery_records(operation_id)",
                "CREATE INDEX IF NOT EXISTS restart_recovery_project_idx ON restart_recovery_records(project_id, service_name)"
            ]
        ),
        SchemaMigration(
            version: 4,
            description: "Operation recovery groups and checkpoints",
            statements: [
                """
                CREATE TABLE IF NOT EXISTS operation_groups (
                    id TEXT PRIMARY KEY,
                    operation_id TEXT NOT NULL,
                    group_kind TEXT NOT NULL,
                    project_id TEXT,
                    service_name TEXT,
                    planned_action_type TEXT NOT NULL,
                    status TEXT NOT NULL,
                    group_idempotency_key TEXT NOT NULL,
                    plan_hash TEXT NOT NULL,
                    checkpoint TEXT NOT NULL,
                    lock_owner TEXT,
                    lock_expires_at TEXT,
                    rollback_available INTEGER NOT NULL DEFAULT 0,
                    manual_recovery_hint_redacted TEXT NOT NULL,
                    created_at TEXT NOT NULL,
                    updated_at TEXT NOT NULL,
                    metadata_json_redacted TEXT NOT NULL
                )
                """,
                """
                CREATE TABLE IF NOT EXISTS operation_group_steps (
                    id TEXT PRIMARY KEY,
                    group_id TEXT NOT NULL,
                    step_key TEXT NOT NULL,
                    direction TEXT NOT NULL,
                    planned_action_type TEXT NOT NULL,
                    service_name TEXT,
                    resource_identifier TEXT,
                    step_idempotency_key TEXT NOT NULL,
                    status TEXT NOT NULL,
                    started_at TEXT,
                    updated_at TEXT NOT NULL,
                    finished_at TEXT,
                    last_error_redacted TEXT,
                    manual_recovery_hint_redacted TEXT NOT NULL,
                    metadata_json_redacted TEXT NOT NULL
                )
                """,
                "CREATE INDEX IF NOT EXISTS operation_groups_operation_idx ON operation_groups(operation_id)",
                "CREATE INDEX IF NOT EXISTS operation_groups_project_idx ON operation_groups(project_id, service_name)",
                "CREATE INDEX IF NOT EXISTS operation_groups_idempotency_idx ON operation_groups(group_idempotency_key)",
                "CREATE UNIQUE INDEX IF NOT EXISTS operation_groups_active_idempotency_idx ON operation_groups(group_idempotency_key) WHERE status = 'active'",
                "CREATE INDEX IF NOT EXISTS operation_groups_lock_idx ON operation_groups(lock_owner, lock_expires_at)",
                "CREATE INDEX IF NOT EXISTS operation_group_steps_group_idx ON operation_group_steps(group_id)",
                "CREATE INDEX IF NOT EXISTS operation_group_steps_idempotency_idx ON operation_group_steps(step_idempotency_key)"
            ]
        ),
        SchemaMigration(
            version: 5,
            description: "Backfill legacy ownership runtime adapter names",
            statements: [
                """
                DELETE FROM ownership_records
                WHERE runtime_adapter = 'runtime-adapter'
                  AND EXISTS (
                    SELECT 1
                    FROM ownership_records AS canonical
                    WHERE canonical.resource_identifier = ownership_records.resource_identifier
                      AND canonical.runtime_adapter = 'AppleContainerApplyAdapter'
                  )
                """,
                """
                UPDATE ownership_records
                SET runtime_adapter = 'AppleContainerApplyAdapter'
                WHERE runtime_adapter = 'runtime-adapter'
                """
            ]
        ),
        SchemaMigration(
            version: 6,
            description: "Versioned runtime identity and exact observation records",
            statements: [
                "ALTER TABLE observed_services ADD COLUMN resource_identifier TEXT NOT NULL DEFAULT ''",
                """
                UPDATE observed_services
                SET resource_identifier = 'hostwright-' || project_name || '-' || service_name
                WHERE resource_identifier = ''
                """,
                "ALTER TABLE observed_services ADD COLUMN networks_json TEXT NOT NULL DEFAULT '[]'",
                "ALTER TABLE ownership_records ADD COLUMN identity_version INTEGER NOT NULL DEFAULT 1"
            ]
        ),
        SchemaMigration(
            version: 7,
            description: "Resource identity, provider binding, and durable saga contracts",
            legacyChecksums: ["fnv1a64:5bf70e7832651a2"],
            implementationRevision: "identity-fencing-provider-binding-backfill-v3",
            statements: [
                "ALTER TABLE projects ADD COLUMN resource_uuid TEXT",
                "ALTER TABLE projects ADD COLUMN manifest_version INTEGER NOT NULL DEFAULT 1",
                "ALTER TABLE projects ADD COLUMN mutation_provider TEXT",
                "ALTER TABLE projects ADD COLUMN provider_generation INTEGER NOT NULL DEFAULT 0",
                "ALTER TABLE desired_services ADD COLUMN resource_uuid TEXT",
                "ALTER TABLE desired_services ADD COLUMN resource_generation INTEGER NOT NULL DEFAULT 1",
                "ALTER TABLE desired_services ADD COLUMN mutation_provider TEXT",
                "ALTER TABLE ownership_records ADD COLUMN resource_uuid TEXT",
                "ALTER TABLE ownership_records ADD COLUMN resource_generation INTEGER NOT NULL DEFAULT 1",
                "ALTER TABLE ownership_records ADD COLUMN project_resource_uuid TEXT",
                "ALTER TABLE ownership_records ADD COLUMN project_generation INTEGER NOT NULL DEFAULT 0",
                "ALTER TABLE ownership_records ADD COLUMN provider_generation INTEGER NOT NULL DEFAULT 0",
                "ALTER TABLE ownership_records ADD COLUMN fencing_token TEXT NOT NULL DEFAULT ''",
                "ALTER TABLE operation_groups ADD COLUMN fencing_token TEXT NOT NULL DEFAULT ''",
                "ALTER TABLE operation_groups ADD COLUMN intent_json_redacted TEXT NOT NULL DEFAULT '{}'",
                "ALTER TABLE operation_groups ADD COLUMN compensation_json_redacted TEXT NOT NULL DEFAULT '[]'",
                "ALTER TABLE operation_groups ADD COLUMN verification_json_redacted TEXT NOT NULL DEFAULT '{}'"
            ],
            finalizationStatements: [
                "CREATE UNIQUE INDEX IF NOT EXISTS projects_resource_uuid_idx ON projects(resource_uuid)",
                "CREATE INDEX IF NOT EXISTS desired_services_resource_uuid_idx ON desired_services(resource_uuid)",
                "CREATE UNIQUE INDEX IF NOT EXISTS ownership_resource_uuid_idx ON ownership_records(resource_uuid)",
                "CREATE INDEX IF NOT EXISTS ownership_project_resource_uuid_idx ON ownership_records(project_resource_uuid)",
                "CREATE UNIQUE INDEX IF NOT EXISTS operation_groups_fencing_token_idx ON operation_groups(fencing_token)"
            ]
        ),
        SchemaMigration(
            version: 8,
            description: "Immutable desired and observed image digest locks",
            statements: [
                """
                CREATE TABLE IF NOT EXISTS image_digest_locks (
                    id TEXT PRIMARY KEY,
                    project_id TEXT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
                    resource_uuid TEXT NOT NULL,
                    service_name TEXT NOT NULL,
                    replica_index INTEGER NOT NULL,
                    state_kind TEXT NOT NULL,
                    lock_schema_version INTEGER NOT NULL,
                    requested_reference TEXT NOT NULL,
                    resolved_reference TEXT NOT NULL,
                    descriptor_digest TEXT NOT NULL,
                    variant_digest TEXT NOT NULL,
                    operating_system TEXT NOT NULL,
                    architecture TEXT NOT NULL,
                    runtime_provider TEXT NOT NULL,
                    provider_generation INTEGER NOT NULL,
                    capability_sha256 TEXT NOT NULL,
                    plan_hash TEXT NOT NULL,
                    operation_group_id TEXT NOT NULL,
                    observation_sha256 TEXT,
                    created_at TEXT NOT NULL,
                    updated_at TEXT NOT NULL,
                    UNIQUE(plan_hash, resource_uuid, state_kind)
                )
                """,
                "CREATE INDEX IF NOT EXISTS image_digest_locks_project_idx ON image_digest_locks(project_id, service_name, replica_index)",
                "CREATE INDEX IF NOT EXISTS image_digest_locks_resource_idx ON image_digest_locks(resource_uuid, state_kind)",
                "CREATE INDEX IF NOT EXISTS image_digest_locks_plan_idx ON image_digest_locks(plan_hash, state_kind)"
            ]
        ),
        SchemaMigration(
            version: 9,
            description: "Verified OCI referrer graphs and narrow retention",
            statements: [
                """
                CREATE TABLE IF NOT EXISTS oci_referrer_discoveries (
                    id TEXT PRIMARY KEY,
                    registry_endpoint TEXT NOT NULL,
                    repository TEXT NOT NULL,
                    subject_digest TEXT NOT NULL,
                    artifact_type TEXT,
                    discovery_mode TEXT NOT NULL,
                    server_filter_applied INTEGER NOT NULL,
                    page_count INTEGER NOT NULL,
                    descriptor_count INTEGER NOT NULL,
                    graph_sha256 TEXT NOT NULL,
                    etag TEXT,
                    complete INTEGER NOT NULL,
                    observed_at TEXT NOT NULL,
                    UNIQUE(registry_endpoint, repository, subject_digest, graph_sha256)
                )
                """,
                """
                CREATE TABLE IF NOT EXISTS oci_referrers (
                    id TEXT PRIMARY KEY,
                    discovery_id TEXT NOT NULL REFERENCES oci_referrer_discoveries(id) ON DELETE CASCADE,
                    registry_endpoint TEXT NOT NULL,
                    repository TEXT NOT NULL,
                    subject_digest TEXT NOT NULL,
                    referrer_digest TEXT NOT NULL,
                    media_type TEXT NOT NULL,
                    artifact_type TEXT,
                    size_bytes INTEGER NOT NULL,
                    annotations_json TEXT NOT NULL,
                    verified_subject INTEGER NOT NULL,
                    observed_at TEXT NOT NULL,
                    UNIQUE(discovery_id, referrer_digest)
                )
                """,
                """
                CREATE TABLE IF NOT EXISTS oci_referrer_cache_objects (
                    digest TEXT PRIMARY KEY,
                    media_type TEXT NOT NULL,
                    size_bytes INTEGER NOT NULL,
                    object_kind TEXT NOT NULL,
                    payload_base64 TEXT NOT NULL,
                    payload_sha256 TEXT NOT NULL,
                    children_json TEXT NOT NULL,
                    created_at TEXT NOT NULL,
                    last_accessed_at TEXT NOT NULL
                )
                """,
                """
                CREATE TABLE IF NOT EXISTS oci_referrer_graph_objects (
                    discovery_id TEXT NOT NULL REFERENCES oci_referrer_discoveries(id) ON DELETE CASCADE,
                    referrer_digest TEXT NOT NULL,
                    object_digest TEXT NOT NULL REFERENCES oci_referrer_cache_objects(digest) ON DELETE RESTRICT,
                    PRIMARY KEY(discovery_id, referrer_digest, object_digest)
                )
                """,
                """
                CREATE TABLE IF NOT EXISTS oci_referrer_retention_leases (
                    id TEXT PRIMARY KEY,
                    discovery_id TEXT NOT NULL REFERENCES oci_referrer_discoveries(id) ON DELETE CASCADE,
                    owner_id TEXT NOT NULL,
                    fencing_token TEXT NOT NULL,
                    acquired_at TEXT NOT NULL,
                    expires_at TEXT NOT NULL,
                    released_at TEXT,
                    UNIQUE(fencing_token)
                )
                """,
                """
                CREATE TABLE IF NOT EXISTS oci_referrer_publications (
                    id TEXT PRIMARY KEY,
                    registry_endpoint TEXT NOT NULL,
                    repository TEXT NOT NULL,
                    subject_digest TEXT NOT NULL,
                    referrer_digest TEXT NOT NULL,
                    ownership_proof_sha256 TEXT NOT NULL,
                    operation_group_id TEXT NOT NULL,
                    cleanup_eligible INTEGER NOT NULL,
                    created_at TEXT NOT NULL,
                    observed_at TEXT NOT NULL,
                    UNIQUE(registry_endpoint, repository, subject_digest, referrer_digest)
                )
                """,
                "CREATE INDEX IF NOT EXISTS oci_referrer_discoveries_subject_idx ON oci_referrer_discoveries(registry_endpoint, repository, subject_digest, observed_at)",
                "CREATE INDEX IF NOT EXISTS oci_referrers_subject_idx ON oci_referrers(registry_endpoint, repository, subject_digest, referrer_digest)",
                "CREATE INDEX IF NOT EXISTS oci_referrer_graph_object_idx ON oci_referrer_graph_objects(object_digest)",
                "CREATE INDEX IF NOT EXISTS oci_referrer_leases_active_idx ON oci_referrer_retention_leases(discovery_id, released_at, expires_at)",
                "CREATE INDEX IF NOT EXISTS oci_referrer_publications_cleanup_idx ON oci_referrer_publications(cleanup_eligible, registry_endpoint, repository, subject_digest)"
            ]
        ),
        SchemaMigration(
            version: 10,
            description: "Exact image trust evidence, exceptions, and subject manifest cache",
            statements: [
                """
                CREATE TABLE IF NOT EXISTS image_trust_exceptions (
                    id TEXT PRIMARY KEY,
                    project_id TEXT NOT NULL,
                    service_name TEXT NOT NULL,
                    descriptor_digest TEXT NOT NULL,
                    policy_sha256 TEXT NOT NULL,
                    reason TEXT NOT NULL,
                    approver TEXT NOT NULL,
                    approved_at TEXT NOT NULL,
                    expires_at TEXT NOT NULL,
                    revoked_at TEXT,
                    idempotency_key TEXT NOT NULL
                )
                """,
                """
                CREATE TABLE IF NOT EXISTS image_trust_verifications (
                    id TEXT PRIMARY KEY,
                    project_id TEXT NOT NULL,
                    service_name TEXT NOT NULL,
                    descriptor_digest TEXT NOT NULL,
                    policy_sha256 TEXT NOT NULL,
                    evidence_graph_sha256 TEXT NOT NULL,
                    evidence_discovery_id TEXT NOT NULL REFERENCES oci_referrer_discoveries(id) ON DELETE RESTRICT,
                    trusted_root_sha256 TEXT NOT NULL,
                    verifier_version TEXT NOT NULL,
                    matched_authority_ids_json TEXT NOT NULL,
                    threshold INTEGER NOT NULL,
                    outcome TEXT NOT NULL CHECK (outcome IN ('passed', 'threshold-not-met')),
                    exception_id TEXT REFERENCES image_trust_exceptions(id) ON DELETE RESTRICT,
                    operation_group_id TEXT NOT NULL REFERENCES operation_groups(id) ON DELETE RESTRICT,
                    created_at TEXT NOT NULL
                )
                """,
                """
                CREATE TABLE IF NOT EXISTS image_trust_subject_manifests (
                    id TEXT PRIMARY KEY,
                    registry_endpoint TEXT NOT NULL,
                    repository TEXT NOT NULL,
                    descriptor_digest TEXT NOT NULL,
                    size_bytes INTEGER NOT NULL,
                    payload_base64 TEXT NOT NULL,
                    payload_sha256 TEXT NOT NULL,
                    observed_at TEXT NOT NULL
                )
                """,
                "CREATE UNIQUE INDEX IF NOT EXISTS image_trust_exceptions_idempotency_idx ON image_trust_exceptions(idempotency_key)",
                "CREATE INDEX IF NOT EXISTS image_trust_exceptions_active_lookup_idx ON image_trust_exceptions(project_id, service_name, descriptor_digest, policy_sha256, approved_at, expires_at, revoked_at)",
                "CREATE INDEX IF NOT EXISTS image_trust_verifications_lookup_idx ON image_trust_verifications(project_id, service_name, descriptor_digest, created_at)",
                "CREATE INDEX IF NOT EXISTS image_trust_verifications_operation_idx ON image_trust_verifications(operation_group_id, created_at)",
                "CREATE UNIQUE INDEX IF NOT EXISTS image_trust_subject_manifests_lookup_idx ON image_trust_subject_manifests(registry_endpoint, repository, descriptor_digest)"
            ]
        ),
        SchemaMigration(
            version: 11,
            description: "Immutable normalized image SBOM evidence records",
            statements: [
                """
                CREATE TABLE IF NOT EXISTS image_sbom_records (
                    id TEXT PRIMARY KEY,
                    project_id TEXT NOT NULL,
                    service_name TEXT NOT NULL,
                    descriptor_digest TEXT NOT NULL,
                    policy_sha256 TEXT NOT NULL,
                    format TEXT NOT NULL CHECK (
                        format IN ('spdx-json', 'cyclonedx-json')
                    ),
                    document_digest TEXT NOT NULL,
                    document_media_type TEXT NOT NULL,
                    evidence_discovery_id TEXT NOT NULL REFERENCES oci_referrer_discoveries(id) ON DELETE RESTRICT,
                    evidence_graph_sha256 TEXT NOT NULL,
                    sbom_referrer_digest TEXT NOT NULL,
                    provenance_descriptor_digest TEXT,
                    provenance_referrer_digest TEXT,
                    component_count INTEGER NOT NULL,
                    normalized_components_sha256 TEXT NOT NULL,
                    operation_group_id TEXT NOT NULL REFERENCES operation_groups(id) ON DELETE RESTRICT,
                    created_at TEXT NOT NULL,
                    CHECK (
                        (provenance_descriptor_digest IS NULL AND provenance_referrer_digest IS NULL)
                        OR (provenance_descriptor_digest IS NOT NULL AND provenance_referrer_digest IS NOT NULL)
                    )
                )
                """,
                "CREATE INDEX IF NOT EXISTS image_sbom_records_subject_idx ON image_sbom_records(project_id, service_name, descriptor_digest, policy_sha256, created_at)",
                "CREATE INDEX IF NOT EXISTS image_sbom_records_operation_idx ON image_sbom_records(operation_group_id, created_at)",
                "CREATE INDEX IF NOT EXISTS image_sbom_records_sbom_cleanup_idx ON image_sbom_records(evidence_discovery_id, sbom_referrer_digest)",
                "CREATE INDEX IF NOT EXISTS image_sbom_records_provenance_cleanup_idx ON image_sbom_records(evidence_discovery_id, provenance_referrer_digest)"
            ]
        ),
        SchemaMigration(
            version: 12,
            description: "Signed vulnerability reports, explainable decisions, and exact exceptions",
            statements: [
                """
                CREATE TABLE IF NOT EXISTS image_vulnerability_reports (
                    id TEXT PRIMARY KEY,
                    project_id TEXT NOT NULL,
                    service_name TEXT NOT NULL,
                    descriptor_digest TEXT NOT NULL,
                    report_digest TEXT NOT NULL,
                    report_referrer_digest TEXT NOT NULL,
                    evidence_discovery_id TEXT NOT NULL REFERENCES oci_referrer_discoveries(id) ON DELETE RESTRICT,
                    evidence_graph_sha256 TEXT NOT NULL,
                    database_id TEXT NOT NULL,
                    database_version TEXT NOT NULL,
                    database_updated_at TEXT NOT NULL,
                    generated_at TEXT NOT NULL,
                    signature_policy_sha256 TEXT NOT NULL,
                    signature_proof_json TEXT NOT NULL,
                    signature_proof_sha256 TEXT NOT NULL,
                    operation_group_id TEXT NOT NULL REFERENCES operation_groups(id) ON DELETE RESTRICT,
                    created_at TEXT NOT NULL,
                    UNIQUE (
                        project_id, service_name, descriptor_digest,
                        report_digest, report_referrer_digest,
                        evidence_discovery_id, evidence_graph_sha256,
                        signature_policy_sha256
                    )
                )
                """,
                """
                CREATE TABLE IF NOT EXISTS image_vulnerability_exceptions (
                    id TEXT PRIMARY KEY,
                    project_id TEXT NOT NULL,
                    service_name TEXT NOT NULL,
                    descriptor_digest TEXT NOT NULL,
                    decision_id TEXT NOT NULL REFERENCES image_vulnerability_decisions(id) ON DELETE RESTRICT,
                    decision_digest TEXT NOT NULL,
                    report_id TEXT NOT NULL REFERENCES image_vulnerability_reports(id) ON DELETE RESTRICT,
                    report_digest TEXT NOT NULL,
                    report_referrer_digest TEXT NOT NULL,
                    policy_sha256 TEXT NOT NULL,
                    signature_policy_sha256 TEXT NOT NULL,
                    database_id TEXT NOT NULL,
                    database_version TEXT NOT NULL,
                    blocked_findings_sha256 TEXT NOT NULL,
                    reason TEXT NOT NULL,
                    approver TEXT NOT NULL,
                    approved_at TEXT NOT NULL,
                    expires_at TEXT NOT NULL,
                    revoked_at TEXT,
                    idempotency_key TEXT NOT NULL,
                    operation_group_id TEXT NOT NULL REFERENCES operation_groups(id) ON DELETE RESTRICT,
                    CHECK (expires_at > approved_at),
                    CHECK (revoked_at IS NULL OR revoked_at >= approved_at)
                )
                """,
                """
                CREATE TABLE IF NOT EXISTS image_vulnerability_decisions (
                    id TEXT PRIMARY KEY,
                    project_id TEXT NOT NULL,
                    service_name TEXT NOT NULL,
                    descriptor_digest TEXT NOT NULL,
                    decision_digest TEXT NOT NULL,
                    report_id TEXT REFERENCES image_vulnerability_reports(id) ON DELETE RESTRICT,
                    policy_sha256 TEXT NOT NULL,
                    signature_policy_sha256 TEXT NOT NULL,
                    evaluator_version TEXT NOT NULL,
                    evaluated_at TEXT NOT NULL,
                    freshness TEXT NOT NULL CHECK (
                        freshness IN ('fresh', 'stale', 'unavailable')
                    ),
                    data_age_seconds INTEGER,
                    candidate_findings_json TEXT NOT NULL,
                    candidate_findings_sha256 TEXT NOT NULL,
                    allowlisted_findings_json TEXT NOT NULL,
                    allowlisted_findings_sha256 TEXT NOT NULL,
                    blocking_findings_json TEXT NOT NULL,
                    blocking_findings_sha256 TEXT NOT NULL,
                    outcome TEXT NOT NULL CHECK (
                        outcome IN ('allowed', 'blocked')
                    ),
                    reason_codes_json TEXT NOT NULL,
                    reason_codes_sha256 TEXT NOT NULL,
                    operation_group_id TEXT NOT NULL REFERENCES operation_groups(id) ON DELETE RESTRICT,
                    created_at TEXT NOT NULL,
                    CHECK (
                        (freshness = 'unavailable'
                            AND report_id IS NULL
                            AND data_age_seconds IS NULL)
                        OR
                        (freshness IN ('fresh', 'stale')
                            AND report_id IS NOT NULL
                            AND data_age_seconds >= 0
                            AND data_age_seconds <= 31536000)
                    )
                )
                """,
                "CREATE INDEX IF NOT EXISTS image_vulnerability_reports_subject_idx ON image_vulnerability_reports(project_id, service_name, descriptor_digest, database_id, database_version, created_at)",
                "CREATE INDEX IF NOT EXISTS image_vulnerability_reports_cleanup_idx ON image_vulnerability_reports(evidence_discovery_id, report_referrer_digest)",
                "CREATE UNIQUE INDEX IF NOT EXISTS image_vulnerability_exceptions_idempotency_idx ON image_vulnerability_exceptions(idempotency_key)",
                "CREATE INDEX IF NOT EXISTS image_vulnerability_exceptions_active_idx ON image_vulnerability_exceptions(project_id, service_name, descriptor_digest, decision_id, decision_digest, report_id, report_digest, report_referrer_digest, policy_sha256, signature_policy_sha256, database_id, database_version, blocked_findings_sha256, approved_at, expires_at, revoked_at)",
                "CREATE INDEX IF NOT EXISTS image_vulnerability_decisions_subject_idx ON image_vulnerability_decisions(project_id, service_name, descriptor_digest, policy_sha256, evaluated_at)",
                "CREATE INDEX IF NOT EXISTS image_vulnerability_decisions_report_idx ON image_vulnerability_decisions(report_id, evaluated_at)",
                "CREATE INDEX IF NOT EXISTS image_vulnerability_decisions_operation_idx ON image_vulnerability_decisions(operation_group_id, created_at)"
            ]
        ),
        SchemaMigration(
            version: 13,
            description: "Immutable exact-image build provenance evidence",
            statements: [
                """
                CREATE TABLE IF NOT EXISTS image_provenance_records (
                    id TEXT PRIMARY KEY,
                    project_id TEXT NOT NULL REFERENCES projects(id) ON DELETE RESTRICT,
                    service_name TEXT NOT NULL,
                    descriptor_digest TEXT NOT NULL,
                    policy_sha256 TEXT NOT NULL,
                    statement_digest TEXT NOT NULL,
                    envelope_digest TEXT NOT NULL,
                    referrer_digest TEXT NOT NULL,
                    evidence_discovery_id TEXT NOT NULL REFERENCES oci_referrer_discoveries(id) ON DELETE RESTRICT,
                    evidence_graph_sha256 TEXT NOT NULL,
                    source_uri TEXT NOT NULL,
                    source_digest TEXT NOT NULL,
                    builder_id TEXT NOT NULL,
                    builder_version TEXT NOT NULL,
                    build_type TEXT NOT NULL,
                    invocation_id TEXT NOT NULL,
                    normalized_materials_sha256 TEXT NOT NULL,
                    command_sha256 TEXT NOT NULL,
                    environment_policy_sha256 TEXT NOT NULL,
                    started_at TEXT NOT NULL,
                    finished_at TEXT NOT NULL,
                    reproducibility_status TEXT NOT NULL CHECK (
                        reproducibility_status IN (
                            'verified', 'not-verified'
                        )
                    ),
                    comparison_digest TEXT,
                    signer_id TEXT NOT NULL,
                    signer_public_key_sha256 TEXT NOT NULL,
                    signature_sha256 TEXT NOT NULL,
                    verifier_version TEXT NOT NULL,
                    verified_at TEXT NOT NULL,
                    operation_group_id TEXT NOT NULL REFERENCES operation_groups(id) ON DELETE RESTRICT,
                    created_at TEXT NOT NULL,
                    CHECK (
                        (reproducibility_status = 'verified'
                            AND comparison_digest IS NOT NULL)
                        OR
                        (reproducibility_status = 'not-verified'
                            AND comparison_digest IS NULL)
                    )
                )
                """,
                "CREATE INDEX IF NOT EXISTS image_provenance_records_subject_idx ON image_provenance_records(project_id, service_name, descriptor_digest, policy_sha256, verified_at)",
                "CREATE INDEX IF NOT EXISTS image_provenance_records_operation_idx ON image_provenance_records(operation_group_id, created_at)",
                "CREATE INDEX IF NOT EXISTS image_provenance_records_cleanup_idx ON image_provenance_records(evidence_discovery_id, referrer_digest)",
                "CREATE INDEX IF NOT EXISTS image_provenance_records_statement_idx ON image_provenance_records(statement_digest, envelope_digest, referrer_digest)"
            ]
        ),
        SchemaMigration(
            version: 14,
            description: "Bounded content accounting and fenced cache leases",
            statements: [
                """
                CREATE TABLE IF NOT EXISTS content_cache_objects (
                    provider_scope TEXT NOT NULL,
                    digest TEXT NOT NULL,
                    content_kind TEXT NOT NULL CHECK (
                        content_kind IN (
                            'runtime-image', 'oci-cache-object'
                        )
                    ),
                    size_bytes INTEGER NOT NULL CHECK (
                        size_bytes >= 0
                        AND size_bytes <= 1099511627776
                    ),
                    pin_policy TEXT NOT NULL CHECK (
                        pin_policy IN (
                            'unpinned', 'operator', 'policy'
                        )
                    ),
                    created_at TEXT NOT NULL,
                    observed_at TEXT NOT NULL,
                    last_used_at TEXT NOT NULL,
                    PRIMARY KEY(provider_scope, digest),
                    CHECK (
                        length(provider_scope) BETWEEN 1 AND 256
                        AND provider_scope
                            NOT GLOB '*[^A-Za-z0-9._:/-]*'
                        AND substr(provider_scope, 1, 1)
                            GLOB '[A-Za-z0-9]'
                    ),
                    CHECK (
                        length(digest) = 71
                        AND substr(digest, 1, 7) = 'sha256:'
                        AND substr(digest, 8) NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        created_at != ''
                        AND observed_at != ''
                        AND last_used_at != ''
                        AND julianday(created_at) IS NOT NULL
                        AND julianday(observed_at) IS NOT NULL
                        AND julianday(last_used_at) IS NOT NULL
                        AND julianday(observed_at)
                            >= julianday(created_at)
                        AND julianday(last_used_at)
                            >= julianday(created_at)
                    )
                )
                """,
                """
                CREATE TABLE IF NOT EXISTS content_cache_references (
                    id TEXT PRIMARY KEY,
                    provider_scope TEXT NOT NULL,
                    reference TEXT NOT NULL,
                    digest TEXT NOT NULL,
                    ownership_operation_id TEXT NOT NULL,
                    ownership_proof_sha256 TEXT NOT NULL,
                    created_at TEXT NOT NULL,
                    observed_at TEXT NOT NULL,
                    FOREIGN KEY(provider_scope, digest)
                        REFERENCES content_cache_objects(
                            provider_scope, digest
                        ) ON DELETE RESTRICT,
                    UNIQUE(provider_scope, reference),
                    CHECK (
                        length(id) = 36
                        AND substr(id, 9, 1) = '-'
                        AND substr(id, 14, 1) = '-'
                        AND substr(id, 19, 1) = '-'
                        AND substr(id, 24, 1) = '-'
                        AND replace(id, '-', '')
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        length(provider_scope) BETWEEN 1 AND 256
                        AND provider_scope
                            NOT GLOB '*[^A-Za-z0-9._:/-]*'
                        AND substr(provider_scope, 1, 1)
                            GLOB '[A-Za-z0-9]'
                    ),
                    CHECK (
                        length(reference) BETWEEN 1 AND 1024
                    ),
                    CHECK (
                        length(digest) = 71
                        AND substr(digest, 1, 7) = 'sha256:'
                        AND substr(digest, 8) NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        length(ownership_operation_id) = 36
                        AND substr(
                            ownership_operation_id, 9, 1
                        ) = '-'
                        AND substr(
                            ownership_operation_id, 14, 1
                        ) = '-'
                        AND substr(
                            ownership_operation_id, 19, 1
                        ) = '-'
                        AND substr(
                            ownership_operation_id, 24, 1
                        ) = '-'
                        AND replace(
                            ownership_operation_id, '-', ''
                        ) NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        length(ownership_proof_sha256) = 64
                        AND ownership_proof_sha256
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        created_at != '' AND observed_at != ''
                        AND julianday(created_at) IS NOT NULL
                        AND julianday(observed_at) IS NOT NULL
                        AND julianday(observed_at)
                            >= julianday(created_at)
                    )
                )
                """,
                """
                CREATE TABLE IF NOT EXISTS content_cache_leases (
                    id TEXT PRIMARY KEY,
                    provider_scope TEXT NOT NULL,
                    digest TEXT NOT NULL,
                    reference TEXT,
                    mode TEXT NOT NULL CHECK (
                        mode IN ('shared', 'exclusive-delete')
                    ),
                    owner_id TEXT NOT NULL,
                    purpose TEXT NOT NULL,
                    fencing_token TEXT NOT NULL UNIQUE,
                    acquired_at TEXT NOT NULL,
                    expires_at TEXT NOT NULL,
                    released_at TEXT,
                    CHECK (
                        length(id) = 36
                        AND substr(id, 9, 1) = '-'
                        AND substr(id, 14, 1) = '-'
                        AND substr(id, 19, 1) = '-'
                        AND substr(id, 24, 1) = '-'
                        AND replace(id, '-', '')
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        length(provider_scope) BETWEEN 1 AND 256
                        AND provider_scope
                            NOT GLOB '*[^A-Za-z0-9._:/-]*'
                        AND substr(provider_scope, 1, 1)
                            GLOB '[A-Za-z0-9]'
                    ),
                    CHECK (
                        length(digest) = 71
                        AND substr(digest, 1, 7) = 'sha256:'
                        AND substr(digest, 8) NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        reference IS NULL
                        OR length(reference) BETWEEN 1 AND 1024
                    ),
                    CHECK (
                        length(owner_id) BETWEEN 1 AND 128
                        AND owner_id NOT GLOB '*[^ -~]*'
                    ),
                    CHECK (
                        length(purpose) BETWEEN 1 AND 128
                        AND purpose NOT GLOB '*[^ -~]*'
                    ),
                    CHECK (
                        length(fencing_token) = 36
                        AND substr(fencing_token, 9, 1) = '-'
                        AND substr(fencing_token, 14, 1) = '-'
                        AND substr(fencing_token, 19, 1) = '-'
                        AND substr(fencing_token, 24, 1) = '-'
                        AND replace(fencing_token, '-', '')
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        acquired_at != ''
                        AND expires_at != ''
                        AND julianday(acquired_at) IS NOT NULL
                        AND julianday(expires_at) IS NOT NULL
                        AND julianday(expires_at)
                            > julianday(acquired_at)
                        AND (
                            julianday(expires_at)
                              - julianday(acquired_at)
                        ) * 86400.0 <= 86400.001
                    ),
                    CHECK (
                        released_at IS NULL OR (
                            julianday(released_at) IS NOT NULL
                            AND julianday(released_at)
                              >= julianday(acquired_at)
                        )
                    )
                )
                """,
                """
                INSERT OR IGNORE INTO content_cache_objects (
                    provider_scope, digest, content_kind, size_bytes,
                    pin_policy, created_at, observed_at, last_used_at
                )
                SELECT
                    'oci-referrer-cache', digest, 'oci-cache-object',
                    size_bytes, 'unpinned', created_at,
                    last_accessed_at, last_accessed_at
                FROM oci_referrer_cache_objects
                """,
                """
                CREATE TRIGGER IF NOT EXISTS
                    content_cache_reference_exclusive_guard
                BEFORE INSERT ON content_cache_references
                WHEN EXISTS (
                    SELECT 1 FROM content_cache_leases
                    WHERE provider_scope = NEW.provider_scope
                      AND mode = 'exclusive-delete'
                      AND released_at IS NULL
                      AND expires_at > NEW.observed_at
                      AND (
                          digest = NEW.digest
                          OR reference = NEW.reference
                      )
                )
                BEGIN
                    SELECT RAISE(
                        ABORT,
                        'active exclusive deletion lease'
                    );
                END
                """,
                """
                CREATE TRIGGER IF NOT EXISTS
                    content_cache_lease_conflict_guard
                BEFORE INSERT ON content_cache_leases
                WHEN (
                    NEW.mode = 'exclusive-delete'
                    AND (
                        EXISTS (
                            SELECT 1 FROM content_cache_objects
                            WHERE provider_scope = NEW.provider_scope
                              AND digest = NEW.digest
                              AND pin_policy != 'unpinned'
                        )
                        OR EXISTS (
                            SELECT 1 FROM content_cache_leases
                            WHERE provider_scope = NEW.provider_scope
                              AND released_at IS NULL
                              AND expires_at > NEW.acquired_at
                              AND (
                                  digest = NEW.digest
                                  OR (
                                      NEW.reference IS NOT NULL
                                      AND reference = NEW.reference
                                  )
                              )
                        )
                    )
                ) OR (
                    NEW.mode = 'shared'
                    AND EXISTS (
                        SELECT 1 FROM content_cache_leases
                        WHERE provider_scope = NEW.provider_scope
                          AND mode = 'exclusive-delete'
                          AND released_at IS NULL
                          AND expires_at > NEW.acquired_at
                          AND (
                              digest = NEW.digest
                              OR (
                                  NEW.reference IS NOT NULL
                                  AND reference = NEW.reference
                              )
                          )
                    )
                )
                BEGIN
                    SELECT RAISE(ABORT, 'content lease conflict');
                END
                """,
                "CREATE INDEX IF NOT EXISTS content_cache_objects_pressure_idx ON content_cache_objects(pin_policy, last_used_at, provider_scope, digest)",
                "CREATE INDEX IF NOT EXISTS content_cache_references_digest_idx ON content_cache_references(provider_scope, digest, reference)",
                "CREATE INDEX IF NOT EXISTS content_cache_references_operation_idx ON content_cache_references(ownership_operation_id, ownership_proof_sha256)",
                "CREATE INDEX IF NOT EXISTS content_cache_leases_digest_active_idx ON content_cache_leases(provider_scope, digest, released_at, expires_at)",
                "CREATE INDEX IF NOT EXISTS content_cache_leases_reference_active_idx ON content_cache_leases(provider_scope, reference, released_at, expires_at)",
                "CREATE INDEX IF NOT EXISTS content_cache_leases_owner_active_idx ON content_cache_leases(owner_id, released_at, expires_at)"
            ]
        ),
        SchemaMigration(
            version: 15,
            description: "Fenced local storage controller and node state",
            statements: [
                """
                CREATE TABLE IF NOT EXISTS storage_volumes (
                    id TEXT PRIMARY KEY,
                    project_id TEXT NOT NULL,
                    name TEXT NOT NULL,
                    provider_id TEXT NOT NULL,
                    provider_volume_id TEXT NOT NULL,
                    topology_node_id TEXT NOT NULL,
                    generation INTEGER NOT NULL CHECK (
                        generation >= 1
                    ),
                    fencing_token TEXT NOT NULL,
                    capacity_bytes INTEGER NOT NULL CHECK (
                        capacity_bytes >= 1
                        AND capacity_bytes <= 1125899906842624
                    ),
                    lifecycle_state TEXT NOT NULL CHECK (
                        lifecycle_state IN (
                            'creating', 'available', 'expanding',
                            'deleting', 'deleted', 'faulted'
                        )
                    ),
                    reclaim_policy TEXT NOT NULL CHECK (
                        reclaim_policy IN (
                            'retain', 'delete',
                            'snapshot-before-delete',
                            'backup-before-delete', 'recycle'
                        )
                    ),
                    access_mode TEXT NOT NULL CHECK (
                        access_mode IN (
                            'read-write-once', 'read-only-many'
                        )
                    ),
                    source_kind TEXT CHECK (
                        source_kind IS NULL
                        OR source_kind IN (
                            'volume', 'snapshot', 'backup'
                        )
                    ),
                    source_id TEXT,
                    operation_group_id TEXT NOT NULL
                        REFERENCES operation_groups(id)
                        ON DELETE RESTRICT,
                    created_at TEXT NOT NULL,
                    updated_at TEXT NOT NULL,
                    UNIQUE(provider_id, provider_volume_id),
                    UNIQUE(project_id, name),
                    CHECK (
                        length(id) = 36
                        AND replace(id, '-', '')
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        length(project_id) BETWEEN 1 AND 256
                        AND project_id
                            NOT GLOB '*[^A-Za-z0-9._:/-]*'
                    ),
                    CHECK (
                        length(name) BETWEEN 1 AND 128
                        AND name NOT GLOB '*[^A-Za-z0-9._-]*'
                    ),
                    CHECK (
                        length(provider_id) BETWEEN 1 AND 256
                        AND provider_id
                            NOT GLOB '*[^A-Za-z0-9._:/-]*'
                    ),
                    CHECK (
                        length(provider_volume_id) BETWEEN 1 AND 512
                        AND provider_volume_id NOT GLOB '*[^ -~]*'
                    ),
                    CHECK (
                        length(topology_node_id) BETWEEN 1 AND 128
                        AND topology_node_id
                            NOT GLOB '*[^A-Za-z0-9._:/-]*'
                    ),
                    CHECK (
                        length(fencing_token) = 36
                        AND replace(fencing_token, '-', '')
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        (source_kind IS NULL AND source_id IS NULL)
                        OR (
                            source_kind IS NOT NULL
                            AND length(source_id) = 36
                            AND replace(source_id, '-', '')
                                NOT GLOB '*[^0-9a-f]*'
                        )
                    ),
                    CHECK (
                        created_at != '' AND updated_at != ''
                        AND julianday(created_at) IS NOT NULL
                        AND julianday(updated_at) IS NOT NULL
                        AND julianday(updated_at)
                            >= julianday(created_at)
                    )
                )
                """,
                """
                CREATE TABLE IF NOT EXISTS storage_attachments (
                    id TEXT PRIMARY KEY,
                    volume_id TEXT NOT NULL
                        REFERENCES storage_volumes(id)
                        ON DELETE RESTRICT,
                    node_id TEXT NOT NULL,
                    node_uuid TEXT NOT NULL,
                    workload_uuid TEXT NOT NULL,
                    attachment_kind TEXT NOT NULL CHECK (
                        attachment_kind IN ('stage', 'publish')
                    ),
                    path TEXT NOT NULL,
                    staging_path TEXT,
                    access_mode TEXT NOT NULL CHECK (
                        access_mode IN (
                            'read-write-once', 'read-only-many'
                        )
                    ),
                    read_only INTEGER NOT NULL CHECK (
                        read_only IN (0, 1)
                    ),
                    generation INTEGER NOT NULL CHECK (
                        generation >= 1
                    ),
                    fencing_token TEXT NOT NULL,
                    lifecycle_state TEXT NOT NULL CHECK (
                        lifecycle_state IN (
                            'attaching', 'attached', 'detaching',
                            'detached', 'faulted',
                            'ambiguous-hold'
                        )
                    ),
                    checkpoint TEXT NOT NULL CHECK (
                        checkpoint IN (
                            'attach-intent-persisted',
                            'attach-fence-acquired',
                            'attach-provider-effect-requested',
                            'attach-provider-observed',
                            'attached-committed',
                            'detach-intent-persisted',
                            'detach-fence-acquired',
                            'detach-provider-effect-requested',
                            'detach-provider-absent-observed',
                            'detached-committed'
                        )
                    ),
                    lease_renewed_at TEXT NOT NULL,
                    lease_expires_at TEXT NOT NULL,
                    operation_id TEXT NOT NULL,
                    idempotency_key TEXT NOT NULL,
                    provider_observation_sha256 TEXT,
                    force_detach_authorization_sha256 TEXT,
                    ambiguous_hold_reason_redacted TEXT,
                    operation_group_id TEXT NOT NULL
                        REFERENCES operation_groups(id)
                        ON DELETE RESTRICT,
                    created_at TEXT NOT NULL,
                    updated_at TEXT NOT NULL,
                    UNIQUE(
                        volume_id, node_uuid, workload_uuid,
                        attachment_kind, path
                    ),
                    CHECK (
                        length(id) = 36
                        AND replace(id, '-', '')
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        length(node_id) BETWEEN 1 AND 128
                        AND node_id NOT GLOB '*[^A-Za-z0-9._:/-]*'
                    ),
                    CHECK (
                        length(node_uuid) = 36
                        AND substr(node_uuid, 9, 1) = '-'
                        AND substr(node_uuid, 14, 1) = '-'
                        AND substr(node_uuid, 19, 1) = '-'
                        AND substr(node_uuid, 24, 1) = '-'
                        AND replace(node_uuid, '-', '')
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        length(workload_uuid) = 36
                        AND substr(workload_uuid, 9, 1) = '-'
                        AND substr(workload_uuid, 14, 1) = '-'
                        AND substr(workload_uuid, 19, 1) = '-'
                        AND substr(workload_uuid, 24, 1) = '-'
                        AND replace(workload_uuid, '-', '')
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        length(path) BETWEEN 1 AND 4096
                        AND substr(path, 1, 1) = '/'
                        AND path NOT GLOB '*[^ -~]*'
                    ),
                    CHECK (
                        (attachment_kind = 'stage'
                            AND staging_path IS NULL
                            AND read_only = 0)
                        OR
                        (attachment_kind = 'publish'
                            AND staging_path IS NOT NULL
                            AND length(staging_path) BETWEEN 1 AND 4096
                            AND substr(staging_path, 1, 1) = '/')
                    ),
                    CHECK (
                        access_mode != 'read-only-many'
                        OR read_only = 1
                    ),
                    CHECK (
                        length(fencing_token) = 36
                        AND replace(fencing_token, '-', '')
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        length(operation_id) = 36
                        AND substr(operation_id, 9, 1) = '-'
                        AND substr(operation_id, 14, 1) = '-'
                        AND substr(operation_id, 19, 1) = '-'
                        AND substr(operation_id, 24, 1) = '-'
                        AND replace(operation_id, '-', '')
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        length(idempotency_key) = 64
                        AND idempotency_key
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        provider_observation_sha256 IS NULL
                        OR (
                            length(provider_observation_sha256) = 64
                            AND provider_observation_sha256
                                NOT GLOB '*[^0-9a-f]*'
                        )
                    ),
                    CHECK (
                        force_detach_authorization_sha256 IS NULL
                        OR (
                            length(
                                force_detach_authorization_sha256
                            ) = 64
                            AND force_detach_authorization_sha256
                                NOT GLOB '*[^0-9a-f]*'
                        )
                    ),
                    CHECK (
                        (
                            lifecycle_state = 'ambiguous-hold'
                            AND ambiguous_hold_reason_redacted
                                IS NOT NULL
                            AND length(
                                ambiguous_hold_reason_redacted
                            ) BETWEEN 1 AND 512
                            AND checkpoint IN (
                                'attach-provider-effect-requested',
                                'detach-provider-effect-requested'
                            )
                        )
                        OR (
                            lifecycle_state != 'ambiguous-hold'
                            AND ambiguous_hold_reason_redacted IS NULL
                        )
                    ),
                    CHECK (
                        lifecycle_state = 'ambiguous-hold'
                        OR (
                            checkpoint IN (
                                'attach-intent-persisted',
                                'attach-fence-acquired',
                                'attach-provider-effect-requested',
                                'attach-provider-observed'
                            )
                            AND lifecycle_state IN (
                                'attaching', 'faulted'
                            )
                        )
                        OR (
                            checkpoint = 'attached-committed'
                            AND lifecycle_state IN (
                                'attached', 'faulted'
                            )
                        )
                        OR (
                            checkpoint IN (
                                'detach-intent-persisted',
                                'detach-fence-acquired',
                                'detach-provider-effect-requested',
                                'detach-provider-absent-observed'
                            )
                            AND lifecycle_state IN (
                                'detaching', 'faulted'
                            )
                        )
                        OR (
                            checkpoint = 'detached-committed'
                            AND lifecycle_state = 'detached'
                        )
                    ),
                    CHECK (
                        checkpoint NOT IN (
                            'attach-provider-observed',
                            'attached-committed',
                            'detach-provider-absent-observed',
                            'detached-committed'
                        )
                        OR provider_observation_sha256 IS NOT NULL
                    ),
                    CHECK (
                        force_detach_authorization_sha256 IS NULL
                        OR checkpoint IN (
                            'detach-intent-persisted',
                            'detach-fence-acquired',
                            'detach-provider-effect-requested',
                            'detach-provider-absent-observed',
                            'detached-committed'
                        )
                    ),
                    CHECK (
                        julianday(lease_renewed_at) IS NOT NULL
                        AND julianday(lease_expires_at) IS NOT NULL
                        AND julianday(lease_expires_at)
                            > julianday(lease_renewed_at)
                        AND (
                            julianday(lease_expires_at)
                              - julianday(lease_renewed_at)
                        ) * 86400.0 <= 900.001
                    ),
                    CHECK (
                        created_at != '' AND updated_at != ''
                        AND julianday(created_at) IS NOT NULL
                        AND julianday(updated_at) IS NOT NULL
                        AND julianday(updated_at)
                            >= julianday(created_at)
                        AND julianday(lease_renewed_at)
                            >= julianday(created_at)
                        AND julianday(lease_renewed_at)
                            <= julianday(updated_at)
                    )
                )
                """,
                """
                CREATE TABLE IF NOT EXISTS storage_snapshots (
                    id TEXT PRIMARY KEY,
                    name TEXT NOT NULL UNIQUE,
                    source_volume_id TEXT NOT NULL
                        REFERENCES storage_volumes(id)
                        ON DELETE RESTRICT,
                    provider_id TEXT NOT NULL,
                    provider_snapshot_id TEXT NOT NULL,
                    consistency_class TEXT NOT NULL CHECK (
                        consistency_class IN (
                            'crash-consistent',
                            'application-consistent'
                        )
                    ),
                    parent_content_tree_sha256 TEXT NOT NULL,
                    content_tree_sha256 TEXT NOT NULL,
                    lineage_json TEXT NOT NULL,
                    generation INTEGER NOT NULL CHECK (
                        generation >= 1
                    ),
                    fencing_token TEXT NOT NULL,
                    size_bytes INTEGER NOT NULL CHECK (
                        size_bytes >= 0
                        AND size_bytes <= 1125899906842624
                    ),
                    lifecycle_state TEXT NOT NULL CHECK (
                        lifecycle_state IN (
                            'creating', 'ready', 'deleting',
                            'deleted', 'faulted'
                        )
                    ),
                    operation_group_id TEXT NOT NULL
                        REFERENCES operation_groups(id)
                        ON DELETE RESTRICT,
                    created_at TEXT NOT NULL,
                    updated_at TEXT NOT NULL,
                    UNIQUE(provider_id, provider_snapshot_id),
                    CHECK (
                        length(id) = 36
                        AND replace(id, '-', '')
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        length(name) BETWEEN 1 AND 128
                        AND name NOT GLOB '*[^A-Za-z0-9._-]*'
                    ),
                    CHECK (
                        length(provider_id) BETWEEN 1 AND 256
                        AND provider_id
                            NOT GLOB '*[^A-Za-z0-9._:/-]*'
                    ),
                    CHECK (
                        length(provider_snapshot_id) BETWEEN 1 AND 512
                        AND provider_snapshot_id NOT GLOB '*[^ -~]*'
                    ),
                    CHECK (
                        length(parent_content_tree_sha256) = 64
                        AND parent_content_tree_sha256
                            NOT GLOB '*[^0-9a-f]*'
                        AND length(content_tree_sha256) = 64
                        AND content_tree_sha256
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        length(lineage_json) BETWEEN 2 AND 16384
                        AND lineage_json NOT GLOB '*[^ -~]*'
                    ),
                    CHECK (
                        length(fencing_token) = 36
                        AND replace(fencing_token, '-', '')
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        created_at != '' AND updated_at != ''
                        AND julianday(created_at) IS NOT NULL
                        AND julianday(updated_at) IS NOT NULL
                        AND julianday(updated_at)
                            >= julianday(created_at)
                    )
                )
                """,
                """
                CREATE TABLE IF NOT EXISTS storage_backups (
                    id TEXT PRIMARY KEY,
                    volume_id TEXT NOT NULL
                        REFERENCES storage_volumes(id)
                        ON DELETE RESTRICT,
                    snapshot_id TEXT
                        REFERENCES storage_snapshots(id)
                        ON DELETE RESTRICT,
                    destination_redacted TEXT NOT NULL,
                    content_sha256 TEXT NOT NULL,
                    size_bytes INTEGER NOT NULL CHECK (
                        size_bytes >= 0
                        AND size_bytes <= 1125899906842624
                    ),
                    generation INTEGER NOT NULL CHECK (
                        generation >= 1
                    ),
                    fencing_token TEXT NOT NULL,
                    lifecycle_state TEXT NOT NULL CHECK (
                        lifecycle_state IN (
                            'creating', 'ready', 'restoring',
                            'deleting', 'deleted', 'faulted'
                        )
                    ),
                    operation_group_id TEXT NOT NULL
                        REFERENCES operation_groups(id)
                        ON DELETE RESTRICT,
                    created_at TEXT NOT NULL,
                    updated_at TEXT NOT NULL,
                    CHECK (
                        length(id) = 36
                        AND replace(id, '-', '')
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        length(destination_redacted)
                            BETWEEN 1 AND 1024
                        AND destination_redacted NOT GLOB '*[^ -~]*'
                    ),
                    CHECK (
                        length(content_sha256) = 64
                        AND content_sha256
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        length(fencing_token) = 36
                        AND replace(fencing_token, '-', '')
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        created_at != '' AND updated_at != ''
                        AND julianday(created_at) IS NOT NULL
                        AND julianday(updated_at) IS NOT NULL
                        AND julianday(updated_at)
                            >= julianday(created_at)
                    )
                )
                """,
                """
                CREATE TABLE IF NOT EXISTS storage_holds (
                    id TEXT PRIMARY KEY,
                    resource_kind TEXT NOT NULL CHECK (
                        resource_kind IN (
                            'volume', 'snapshot', 'backup'
                        )
                    ),
                    resource_id TEXT NOT NULL,
                    reason_redacted TEXT NOT NULL,
                    generation INTEGER NOT NULL CHECK (
                        generation >= 1
                    ),
                    fencing_token TEXT NOT NULL,
                    operation_group_id TEXT NOT NULL
                        REFERENCES operation_groups(id)
                        ON DELETE RESTRICT,
                    created_at TEXT NOT NULL,
                    expires_at TEXT,
                    released_at TEXT,
                    CHECK (
                        length(id) = 36
                        AND replace(id, '-', '')
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        length(resource_id) = 36
                        AND replace(resource_id, '-', '')
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        length(reason_redacted) BETWEEN 1 AND 512
                        AND reason_redacted NOT GLOB '*[^ -~]*'
                    ),
                    CHECK (
                        length(fencing_token) = 36
                        AND replace(fencing_token, '-', '')
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        created_at != ''
                        AND julianday(created_at) IS NOT NULL
                        AND (
                            expires_at IS NULL
                            OR (
                                julianday(expires_at) IS NOT NULL
                                AND julianday(expires_at)
                                    > julianday(created_at)
                            )
                        )
                        AND (
                            released_at IS NULL
                            OR (
                                julianday(released_at) IS NOT NULL
                                AND julianday(released_at)
                                    >= julianday(created_at)
                            )
                        )
                    )
                )
                """,
                """
                CREATE TABLE IF NOT EXISTS storage_orphans (
                    id TEXT PRIMARY KEY,
                    provider_id TEXT NOT NULL,
                    resource_kind TEXT NOT NULL CHECK (
                        resource_kind IN (
                            'volume', 'attachment',
                            'snapshot', 'backup'
                        )
                    ),
                    provider_resource_id_hash TEXT NOT NULL,
                    ownership_proof_sha256 TEXT,
                    generation INTEGER NOT NULL CHECK (
                        generation >= 1
                    ),
                    fencing_token TEXT NOT NULL,
                    lifecycle_state TEXT NOT NULL CHECK (
                        lifecycle_state IN (
                            'discovered', 'held',
                            'reclaimed', 'ignored'
                        )
                    ),
                    operation_group_id TEXT NOT NULL
                        REFERENCES operation_groups(id)
                        ON DELETE RESTRICT,
                    discovered_at TEXT NOT NULL,
                    resolved_at TEXT,
                    UNIQUE(
                        provider_id, resource_kind,
                        provider_resource_id_hash
                    ),
                    CHECK (
                        length(id) = 36
                        AND replace(id, '-', '')
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        length(provider_id) BETWEEN 1 AND 256
                        AND provider_id
                            NOT GLOB '*[^A-Za-z0-9._:/-]*'
                    ),
                    CHECK (
                        length(provider_resource_id_hash) = 64
                        AND provider_resource_id_hash
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        ownership_proof_sha256 IS NULL
                        OR (
                            length(ownership_proof_sha256) = 64
                            AND ownership_proof_sha256
                                NOT GLOB '*[^0-9a-f]*'
                        )
                    ),
                    CHECK (
                        lifecycle_state != 'reclaimed'
                        OR ownership_proof_sha256 IS NOT NULL
                    ),
                    CHECK (
                        length(fencing_token) = 36
                        AND replace(fencing_token, '-', '')
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        discovered_at != ''
                        AND julianday(discovered_at) IS NOT NULL
                        AND (
                            resolved_at IS NULL
                            OR (
                                julianday(resolved_at) IS NOT NULL
                                AND julianday(resolved_at)
                                    >= julianday(discovered_at)
                            )
                        )
                        AND (
                            (
                                lifecycle_state IN (
                                    'discovered', 'held'
                                )
                                AND resolved_at IS NULL
                            )
                            OR (
                                lifecycle_state IN (
                                    'reclaimed', 'ignored'
                                )
                                AND resolved_at IS NOT NULL
                            )
                        )
                    )
                )
                """,
                """
                CREATE TABLE IF NOT EXISTS storage_capacity_samples (
                    id TEXT PRIMARY KEY,
                    provider_id TEXT NOT NULL,
                    topology_node_id TEXT NOT NULL,
                    source TEXT NOT NULL CHECK (
                        source IN (
                            'statfs', 'provider',
                            'reconciled-state'
                        )
                    ),
                    requested_bytes INTEGER NOT NULL,
                    reserved_bytes INTEGER NOT NULL,
                    used_bytes INTEGER NOT NULL,
                    reclaimable_bytes INTEGER NOT NULL,
                    available_bytes INTEGER NOT NULL,
                    total_bytes INTEGER NOT NULL,
                    requested_inodes INTEGER NOT NULL,
                    reserved_inodes INTEGER NOT NULL,
                    used_inodes INTEGER NOT NULL,
                    reclaimable_inodes INTEGER NOT NULL,
                    available_inodes INTEGER NOT NULL,
                    total_inodes INTEGER NOT NULL,
                    quota_enforcement_mode TEXT NOT NULL CHECK (
                        quota_enforcement_mode IN (
                            'hard', 'logical', 'unavailable'
                        )
                    ),
                    quota_evidence_sha256 TEXT,
                    pressure_level TEXT NOT NULL CHECK (
                        pressure_level IN (
                            'normal', 'warning',
                            'critical', 'emergency'
                        )
                    ),
                    sample_digest_sha256 TEXT NOT NULL,
                    captured_at_ms INTEGER NOT NULL CHECK (
                        captured_at_ms >= 0
                    ),
                    valid_until_ms INTEGER NOT NULL,
                    fencing_token TEXT NOT NULL,
                    operation_group_id TEXT NOT NULL
                        REFERENCES operation_groups(id)
                        ON DELETE RESTRICT,
                    created_at TEXT NOT NULL,
                    CHECK (
                        length(id) = 36
                        AND replace(id, '-', '')
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        length(provider_id) BETWEEN 1 AND 256
                        AND provider_id
                            NOT GLOB '*[^A-Za-z0-9._:/-]*'
                    ),
                    CHECK (
                        length(topology_node_id) BETWEEN 1 AND 128
                        AND topology_node_id
                            NOT GLOB '*[^A-Za-z0-9._:/-]*'
                    ),
                    CHECK (
                        requested_bytes BETWEEN 0 AND 1125899906842624
                        AND reserved_bytes BETWEEN 0 AND 1125899906842624
                        AND used_bytes BETWEEN 0 AND 1125899906842624
                        AND reclaimable_bytes BETWEEN 0 AND 1125899906842624
                        AND available_bytes BETWEEN 0 AND 1125899906842624
                        AND total_bytes BETWEEN 1 AND 1125899906842624
                        AND used_bytes <= total_bytes
                        AND available_bytes <= total_bytes
                        AND reclaimable_bytes <= used_bytes
                        AND used_bytes <= total_bytes - available_bytes
                    ),
                    CHECK (
                        requested_inodes BETWEEN 0 AND 9007199254740991
                        AND reserved_inodes BETWEEN 0 AND 9007199254740991
                        AND used_inodes BETWEEN 0 AND 9007199254740991
                        AND reclaimable_inodes BETWEEN 0 AND 9007199254740991
                        AND available_inodes BETWEEN 0 AND 9007199254740991
                        AND total_inodes BETWEEN 1 AND 9007199254740991
                        AND used_inodes <= total_inodes
                        AND available_inodes <= total_inodes
                        AND reclaimable_inodes <= used_inodes
                        AND used_inodes <= total_inodes - available_inodes
                    ),
                    CHECK (
                        (
                            quota_enforcement_mode = 'hard'
                            AND quota_evidence_sha256 IS NOT NULL
                        )
                        OR quota_enforcement_mode != 'hard'
                    ),
                    CHECK (
                        quota_evidence_sha256 IS NULL
                        OR (
                            length(quota_evidence_sha256) = 64
                            AND quota_evidence_sha256
                                NOT GLOB '*[^0-9a-f]*'
                        )
                    ),
                    CHECK (
                        length(sample_digest_sha256) = 64
                        AND sample_digest_sha256
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        valid_until_ms > captured_at_ms
                        AND valid_until_ms - captured_at_ms
                            <= 900000
                    ),
                    CHECK (
                        length(fencing_token) = 36
                        AND replace(fencing_token, '-', '')
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        created_at != ''
                        AND julianday(created_at) IS NOT NULL
                    )
                )
                """,
                """
                CREATE TABLE IF NOT EXISTS storage_quotas (
                    id TEXT PRIMARY KEY,
                    resource_id TEXT NOT NULL,
                    provider_id TEXT NOT NULL,
                    byte_limit INTEGER,
                    inode_limit INTEGER,
                    enforcement_mode TEXT NOT NULL CHECK (
                        enforcement_mode IN (
                            'hard', 'logical', 'unavailable'
                        )
                    ),
                    enforcement_evidence_sha256 TEXT,
                    generation INTEGER NOT NULL CHECK (
                        generation >= 1
                    ),
                    fencing_token TEXT NOT NULL,
                    lifecycle_state TEXT NOT NULL CHECK (
                        lifecycle_state IN (
                            'active', 'releasing',
                            'released', 'faulted'
                        )
                    ),
                    retry_attempt INTEGER NOT NULL CHECK (
                        retry_attempt BETWEEN 1 AND 3
                    ),
                    recovery_checkpoint TEXT NOT NULL CHECK (
                        recovery_checkpoint IN (
                            'admission-pending',
                            'sample-validated', 'admitted',
                            'throttled', 'rejected', 'cancelled',
                            'observation-required'
                        )
                    ),
                    operation_id TEXT NOT NULL,
                    idempotency_key TEXT NOT NULL,
                    operation_group_id TEXT NOT NULL
                        REFERENCES operation_groups(id)
                        ON DELETE RESTRICT,
                    created_at TEXT NOT NULL,
                    updated_at TEXT NOT NULL,
                    UNIQUE(resource_id, provider_id),
                    CHECK (
                        length(id) = 36
                        AND replace(id, '-', '')
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        length(resource_id) = 36
                        AND replace(resource_id, '-', '')
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        length(provider_id) BETWEEN 1 AND 256
                        AND provider_id
                            NOT GLOB '*[^A-Za-z0-9._:/-]*'
                    ),
                    CHECK (
                        (byte_limit IS NOT NULL OR inode_limit IS NOT NULL)
                        AND (
                            byte_limit IS NULL
                            OR byte_limit
                                BETWEEN 0 AND 1125899906842624
                        )
                        AND (
                            inode_limit IS NULL
                            OR inode_limit
                                BETWEEN 0 AND 9007199254740991
                        )
                    ),
                    CHECK (
                        (
                            enforcement_mode = 'hard'
                            AND enforcement_evidence_sha256 IS NOT NULL
                        )
                        OR enforcement_mode != 'hard'
                    ),
                    CHECK (
                        enforcement_evidence_sha256 IS NULL
                        OR (
                            length(enforcement_evidence_sha256) = 64
                            AND enforcement_evidence_sha256
                                NOT GLOB '*[^0-9a-f]*'
                        )
                    ),
                    CHECK (
                        length(fencing_token) = 36
                        AND replace(fencing_token, '-', '')
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        length(operation_id) = 36
                        AND replace(operation_id, '-', '')
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        length(idempotency_key) = 64
                        AND idempotency_key
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        created_at != '' AND updated_at != ''
                        AND julianday(created_at) IS NOT NULL
                        AND julianday(updated_at) IS NOT NULL
                        AND julianday(updated_at)
                            >= julianday(created_at)
                    )
                )
                """,
                """
                CREATE TABLE IF NOT EXISTS
                    storage_capacity_admissions (
                    id TEXT PRIMARY KEY,
                    sample_id TEXT NOT NULL
                        REFERENCES storage_capacity_samples(id)
                        ON DELETE RESTRICT,
                    sample_digest_sha256 TEXT NOT NULL,
                    action TEXT NOT NULL CHECK (
                        action IN (
                            'create', 'expand', 'attach',
                            'restore', 'snapshot', 'backup',
                            'garbage-collect'
                        )
                    ),
                    additional_bytes INTEGER NOT NULL CHECK (
                        additional_bytes
                            BETWEEN 0 AND 1125899906842624
                    ),
                    additional_inodes INTEGER NOT NULL CHECK (
                        additional_inodes
                            BETWEEN 0 AND 9007199254740991
                    ),
                    writable INTEGER NOT NULL CHECK (
                        writable IN (0, 1)
                    ),
                    operation_id TEXT NOT NULL,
                    idempotency_key TEXT NOT NULL,
                    disposition TEXT NOT NULL CHECK (
                        disposition IN (
                            'admit', 'throttle', 'reject',
                            'cancelled', 'recovery-required'
                        )
                    ),
                    reason TEXT NOT NULL CHECK (
                        reason IN (
                            'admitted', 'warning-pressure',
                            'critical-pressure',
                            'emergency-pressure', 'stale-sample',
                            'bytes-exhausted', 'inodes-exhausted',
                            'quota-exceeded',
                            'hard-quota-unavailable',
                            'retry-exhausted', 'cancelled',
                            'timed-out', 'ambiguous-effect'
                        )
                    ),
                    pressure_level TEXT NOT NULL CHECK (
                        pressure_level IN (
                            'normal', 'warning',
                            'critical', 'emergency'
                        )
                    ),
                    retry_disposition TEXT NOT NULL CHECK (
                        retry_disposition IN (
                            'never', 'after-fresh-sample',
                            'resume-from-checkpoint'
                        )
                    ),
                    recovery_checkpoint TEXT NOT NULL CHECK (
                        recovery_checkpoint IN (
                            'admission-pending',
                            'sample-validated', 'admitted',
                            'throttled', 'rejected', 'cancelled',
                            'observation-required'
                        )
                    ),
                    attempt INTEGER NOT NULL,
                    maximum_attempts INTEGER NOT NULL,
                    effective_available_bytes INTEGER NOT NULL,
                    effective_available_inodes INTEGER NOT NULL,
                    fencing_token TEXT NOT NULL,
                    operation_group_id TEXT NOT NULL
                        REFERENCES operation_groups(id)
                        ON DELETE RESTRICT,
                    created_at TEXT NOT NULL,
                    UNIQUE(operation_id, attempt),
                    CHECK (
                        length(id) = 36
                        AND replace(id, '-', '')
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        length(sample_digest_sha256) = 64
                        AND sample_digest_sha256
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        length(operation_id) = 36
                        AND replace(operation_id, '-', '')
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        length(idempotency_key) = 64
                        AND idempotency_key
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        attempt BETWEEN 1 AND 3
                        AND maximum_attempts BETWEEN 1 AND 3
                        AND attempt <= maximum_attempts
                    ),
                    CHECK (
                        effective_available_bytes
                            BETWEEN 0 AND 1125899906842624
                        AND effective_available_inodes
                            BETWEEN 0 AND 9007199254740991
                    ),
                    CHECK (
                        length(fencing_token) = 36
                        AND replace(fencing_token, '-', '')
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        created_at != ''
                        AND julianday(created_at) IS NOT NULL
                    )
                )
                """,
                "CREATE INDEX IF NOT EXISTS storage_volumes_provider_idx ON storage_volumes(provider_id, provider_volume_id, lifecycle_state)",
                "CREATE INDEX IF NOT EXISTS storage_volumes_project_idx ON storage_volumes(project_id, lifecycle_state, name)",
                "CREATE INDEX IF NOT EXISTS storage_volumes_topology_idx ON storage_volumes(topology_node_id, lifecycle_state, name)",
                "CREATE INDEX IF NOT EXISTS storage_volumes_operation_idx ON storage_volumes(operation_group_id, updated_at)",
                "CREATE INDEX IF NOT EXISTS storage_attachments_volume_idx ON storage_attachments(volume_id, node_uuid, workload_uuid, attachment_kind, lifecycle_state)",
                "CREATE INDEX IF NOT EXISTS storage_attachments_operation_idx ON storage_attachments(operation_group_id, updated_at)",
                "CREATE INDEX IF NOT EXISTS storage_attachments_lease_idx ON storage_attachments(lease_expires_at, lifecycle_state, volume_id)",
                "CREATE UNIQUE INDEX IF NOT EXISTS storage_attachments_single_writer_idx ON storage_attachments(volume_id) WHERE read_only = 0 AND lifecycle_state != 'detached'",
                "CREATE UNIQUE INDEX IF NOT EXISTS storage_attachments_holder_active_idx ON storage_attachments(volume_id, node_uuid, workload_uuid) WHERE lifecycle_state != 'detached'",
                "CREATE INDEX IF NOT EXISTS storage_snapshots_source_idx ON storage_snapshots(source_volume_id, lifecycle_state, created_at)",
                "CREATE INDEX IF NOT EXISTS storage_snapshots_operation_idx ON storage_snapshots(operation_group_id, updated_at)",
                "CREATE INDEX IF NOT EXISTS storage_backups_volume_idx ON storage_backups(volume_id, snapshot_id, lifecycle_state, created_at)",
                "CREATE INDEX IF NOT EXISTS storage_backups_operation_idx ON storage_backups(operation_group_id, updated_at)",
                "CREATE INDEX IF NOT EXISTS storage_holds_resource_idx ON storage_holds(resource_kind, resource_id, released_at, expires_at)",
                "CREATE UNIQUE INDEX IF NOT EXISTS storage_holds_active_idx ON storage_holds(resource_kind, resource_id) WHERE released_at IS NULL",
                "CREATE INDEX IF NOT EXISTS storage_orphans_provider_idx ON storage_orphans(provider_id, resource_kind, lifecycle_state, discovered_at)",
                "CREATE INDEX IF NOT EXISTS storage_orphans_operation_idx ON storage_orphans(operation_group_id, discovered_at)",
                "CREATE INDEX IF NOT EXISTS storage_capacity_samples_latest_idx ON storage_capacity_samples(provider_id, topology_node_id, captured_at_ms DESC, id)",
                "CREATE INDEX IF NOT EXISTS storage_capacity_samples_operation_idx ON storage_capacity_samples(operation_group_id, created_at)",
                "CREATE INDEX IF NOT EXISTS storage_quotas_resource_idx ON storage_quotas(resource_id, provider_id, lifecycle_state)",
                "CREATE INDEX IF NOT EXISTS storage_quotas_operation_idx ON storage_quotas(operation_group_id, updated_at)",
                "CREATE INDEX IF NOT EXISTS storage_capacity_admissions_operation_idx ON storage_capacity_admissions(operation_id, attempt DESC)",
                "CREATE INDEX IF NOT EXISTS storage_capacity_admissions_sample_idx ON storage_capacity_admissions(sample_id, created_at)"
            ]
        ),
        SchemaMigration(
            version: 16,
            description: "Fenced project network, attachment, DNS, and service tunnel state",
            statements: [
                """
                CREATE TABLE IF NOT EXISTS network_resources (
                    id TEXT PRIMARY KEY,
                    project_uuid TEXT NOT NULL
                        REFERENCES projects(resource_uuid)
                        ON DELETE RESTRICT,
                    name TEXT NOT NULL,
                    runtime_name TEXT NOT NULL,
                    generation INTEGER NOT NULL CHECK (
                        generation >= 1
                    ),
                    provider_id TEXT NOT NULL CHECK (
                        provider_id IN (
                            'apple-container-cli',
                            'apple-containerization'
                        )
                    ),
                    provider_generation INTEGER NOT NULL CHECK (
                        provider_generation >= 1
                    ),
                    fencing_token TEXT NOT NULL,
                    driver TEXT NOT NULL CHECK (
                        driver IN ('nat', 'host-only')
                    ),
                    requested_ipv4 TEXT NOT NULL,
                    requested_ipv6 TEXT NOT NULL,
                    observed_ipv4_json TEXT NOT NULL,
                    observed_ipv6_json TEXT NOT NULL,
                    desired_sha256 TEXT NOT NULL,
                    observed_sha256 TEXT,
                    lifecycle_state TEXT NOT NULL CHECK (
                        lifecycle_state IN (
                            'creating', 'available', 'deleting',
                            'deleted', 'faulted'
                        )
                    ),
                    finalizer_state TEXT NOT NULL CHECK (
                        finalizer_state IN (
                            'pending', 'active', 'releasing',
                            'released', 'quarantined'
                        )
                    ),
                    operation_group_id TEXT NOT NULL
                        REFERENCES operation_groups(id)
                        ON DELETE RESTRICT,
                    created_at TEXT NOT NULL,
                    updated_at TEXT NOT NULL,
                    UNIQUE(project_uuid, name),
                    UNIQUE(provider_id, runtime_name),
                    CHECK (
                        length(id) = 36
                        AND substr(id, 9, 1) = '-'
                        AND substr(id, 14, 1) = '-'
                        AND substr(id, 19, 1) = '-'
                        AND substr(id, 24, 1) = '-'
                        AND replace(id, '-', '')
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        length(project_uuid) = 36
                        AND substr(project_uuid, 9, 1) = '-'
                        AND substr(project_uuid, 14, 1) = '-'
                        AND substr(project_uuid, 19, 1) = '-'
                        AND substr(project_uuid, 24, 1) = '-'
                        AND replace(project_uuid, '-', '')
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        length(name) BETWEEN 1 AND 63
                        AND name NOT GLOB '*[^a-z0-9-]*'
                        AND substr(name, 1, 1) GLOB '[a-z0-9]'
                        AND substr(name, -1, 1) GLOB '[a-z0-9]'
                    ),
                    CHECK (
                        length(runtime_name) BETWEEN 1 AND 128
                        AND runtime_name
                            NOT GLOB '*[^A-Za-z0-9._-]*'
                        AND substr(runtime_name, 1, 1)
                            GLOB '[A-Za-z0-9]'
                    ),
                    CHECK (
                        length(fencing_token) = 36
                        AND substr(fencing_token, 9, 1) = '-'
                        AND substr(fencing_token, 14, 1) = '-'
                        AND substr(fencing_token, 19, 1) = '-'
                        AND substr(fencing_token, 24, 1) = '-'
                        AND replace(fencing_token, '-', '')
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        length(requested_ipv4) BETWEEN 3 AND 128
                        AND requested_ipv4 NOT GLOB '*[^ -~]*'
                        AND length(requested_ipv6) BETWEEN 3 AND 128
                        AND requested_ipv6 NOT GLOB '*[^ -~]*'
                    ),
                    CHECK (
                        json_valid(observed_ipv4_json)
                        AND json_type(observed_ipv4_json) = 'array'
                        AND length(observed_ipv4_json) <= 16384
                        AND json_valid(observed_ipv6_json)
                        AND json_type(observed_ipv6_json) = 'array'
                        AND length(observed_ipv6_json) <= 16384
                    ),
                    CHECK (
                        length(desired_sha256) = 64
                        AND desired_sha256
                            NOT GLOB '*[^0-9a-f]*'
                        AND (
                            observed_sha256 IS NULL
                            OR (
                                length(observed_sha256) = 64
                                AND observed_sha256
                                    NOT GLOB '*[^0-9a-f]*'
                            )
                        )
                    ),
                    CHECK (
                        (lifecycle_state = 'creating'
                            AND finalizer_state = 'pending')
                        OR (lifecycle_state = 'available'
                            AND finalizer_state = 'active'
                            AND observed_sha256 IS NOT NULL)
                        OR (lifecycle_state = 'deleting'
                            AND finalizer_state = 'releasing')
                        OR (lifecycle_state = 'deleted'
                            AND finalizer_state = 'released'
                            AND observed_sha256 IS NOT NULL)
                        OR (lifecycle_state = 'faulted'
                            AND finalizer_state IN (
                                'active', 'releasing', 'quarantined'
                            ))
                    ),
                    CHECK (
                        created_at != '' AND updated_at != ''
                        AND julianday(created_at) IS NOT NULL
                        AND julianday(updated_at) IS NOT NULL
                        AND julianday(updated_at)
                            >= julianday(created_at)
                    )
                )
                """,
                """
                CREATE TABLE IF NOT EXISTS network_attachments (
                    id TEXT PRIMARY KEY,
                    network_uuid TEXT NOT NULL
                        REFERENCES network_resources(id)
                        ON DELETE RESTRICT,
                    project_uuid TEXT NOT NULL
                        REFERENCES projects(resource_uuid)
                        ON DELETE RESTRICT,
                    resource_uuid TEXT NOT NULL,
                    generation INTEGER NOT NULL CHECK (
                        generation >= 1
                    ),
                    provider_id TEXT NOT NULL CHECK (
                        provider_id IN (
                            'apple-container-cli',
                            'apple-containerization'
                        )
                    ),
                    provider_generation INTEGER NOT NULL CHECK (
                        provider_generation >= 1
                    ),
                    fencing_token TEXT NOT NULL,
                    desired_sha256 TEXT NOT NULL,
                    observed_sha256 TEXT,
                    lifecycle_state TEXT NOT NULL CHECK (
                        lifecycle_state IN (
                            'attaching', 'attached', 'detaching',
                            'detached', 'faulted'
                        )
                    ),
                    finalizer_state TEXT NOT NULL CHECK (
                        finalizer_state IN (
                            'pending', 'active', 'releasing',
                            'released', 'quarantined'
                        )
                    ),
                    operation_group_id TEXT NOT NULL
                        REFERENCES operation_groups(id)
                        ON DELETE RESTRICT,
                    created_at TEXT NOT NULL,
                    updated_at TEXT NOT NULL,
                    UNIQUE(network_uuid, resource_uuid),
                    CHECK (
                        length(id) = 36
                        AND substr(id, 9, 1) = '-'
                        AND substr(id, 14, 1) = '-'
                        AND substr(id, 19, 1) = '-'
                        AND substr(id, 24, 1) = '-'
                        AND replace(id, '-', '')
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        length(network_uuid) = 36
                        AND substr(network_uuid, 9, 1) = '-'
                        AND substr(network_uuid, 14, 1) = '-'
                        AND substr(network_uuid, 19, 1) = '-'
                        AND substr(network_uuid, 24, 1) = '-'
                        AND replace(network_uuid, '-', '')
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        length(project_uuid) = 36
                        AND substr(project_uuid, 9, 1) = '-'
                        AND substr(project_uuid, 14, 1) = '-'
                        AND substr(project_uuid, 19, 1) = '-'
                        AND substr(project_uuid, 24, 1) = '-'
                        AND replace(project_uuid, '-', '')
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        length(resource_uuid) = 36
                        AND substr(resource_uuid, 9, 1) = '-'
                        AND substr(resource_uuid, 14, 1) = '-'
                        AND substr(resource_uuid, 19, 1) = '-'
                        AND substr(resource_uuid, 24, 1) = '-'
                        AND replace(resource_uuid, '-', '')
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        length(fencing_token) = 36
                        AND substr(fencing_token, 9, 1) = '-'
                        AND substr(fencing_token, 14, 1) = '-'
                        AND substr(fencing_token, 19, 1) = '-'
                        AND substr(fencing_token, 24, 1) = '-'
                        AND replace(fencing_token, '-', '')
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        length(desired_sha256) = 64
                        AND desired_sha256
                            NOT GLOB '*[^0-9a-f]*'
                        AND (
                            observed_sha256 IS NULL
                            OR (
                                length(observed_sha256) = 64
                                AND observed_sha256
                                    NOT GLOB '*[^0-9a-f]*'
                            )
                        )
                    ),
                    CHECK (
                        (lifecycle_state = 'attaching'
                            AND finalizer_state = 'pending')
                        OR (lifecycle_state = 'attached'
                            AND finalizer_state = 'active'
                            AND observed_sha256 IS NOT NULL)
                        OR (lifecycle_state = 'detaching'
                            AND finalizer_state = 'releasing')
                        OR (lifecycle_state = 'detached'
                            AND finalizer_state = 'released'
                            AND observed_sha256 IS NOT NULL)
                        OR (lifecycle_state = 'faulted'
                            AND finalizer_state IN (
                                'active', 'releasing', 'quarantined'
                            ))
                    ),
                    CHECK (
                        created_at != '' AND updated_at != ''
                        AND julianday(created_at) IS NOT NULL
                        AND julianday(updated_at) IS NOT NULL
                        AND julianday(updated_at)
                            >= julianday(created_at)
                    )
                )
                """,
                """
                CREATE TABLE IF NOT EXISTS network_dns_instances (
                    id TEXT PRIMARY KEY,
                    project_uuid TEXT NOT NULL
                        REFERENCES projects(resource_uuid)
                        ON DELETE RESTRICT,
                    generation INTEGER NOT NULL CHECK (
                        generation >= 1
                    ),
                    provider_id TEXT NOT NULL CHECK (
                        provider_id IN (
                            'apple-container-cli',
                            'apple-containerization'
                        )
                    ),
                    provider_generation INTEGER NOT NULL CHECK (
                        provider_generation >= 1
                    ),
                    fencing_token TEXT NOT NULL,
                    desired_sha256 TEXT NOT NULL,
                    observed_sha256 TEXT,
                    lifecycle_state TEXT NOT NULL CHECK (
                        lifecycle_state IN (
                            'creating', 'available', 'deleting',
                            'deleted', 'faulted'
                        )
                    ),
                    finalizer_state TEXT NOT NULL CHECK (
                        finalizer_state IN (
                            'pending', 'active', 'releasing',
                            'released', 'quarantined'
                        )
                    ),
                    last_ready_record_sha256 TEXT,
                    operation_group_id TEXT NOT NULL
                        REFERENCES operation_groups(id)
                        ON DELETE RESTRICT,
                    UNIQUE(project_uuid),
                    CHECK (
                        length(id) = 36
                        AND substr(id, 9, 1) = '-'
                        AND substr(id, 14, 1) = '-'
                        AND substr(id, 19, 1) = '-'
                        AND substr(id, 24, 1) = '-'
                        AND replace(id, '-', '')
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        length(project_uuid) = 36
                        AND substr(project_uuid, 9, 1) = '-'
                        AND substr(project_uuid, 14, 1) = '-'
                        AND substr(project_uuid, 19, 1) = '-'
                        AND substr(project_uuid, 24, 1) = '-'
                        AND replace(project_uuid, '-', '')
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        length(fencing_token) = 36
                        AND substr(fencing_token, 9, 1) = '-'
                        AND substr(fencing_token, 14, 1) = '-'
                        AND substr(fencing_token, 19, 1) = '-'
                        AND substr(fencing_token, 24, 1) = '-'
                        AND replace(fencing_token, '-', '')
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        length(desired_sha256) = 64
                        AND desired_sha256
                            NOT GLOB '*[^0-9a-f]*'
                        AND (
                            observed_sha256 IS NULL
                            OR (
                                length(observed_sha256) = 64
                                AND observed_sha256
                                    NOT GLOB '*[^0-9a-f]*'
                            )
                        )
                        AND (
                            last_ready_record_sha256 IS NULL
                            OR (
                                length(last_ready_record_sha256) = 64
                                AND last_ready_record_sha256
                                    NOT GLOB '*[^0-9a-f]*'
                            )
                        )
                    ),
                    CHECK (
                        (lifecycle_state = 'creating'
                            AND finalizer_state = 'pending'
                            AND observed_sha256 IS NULL
                            AND last_ready_record_sha256 IS NULL)
                        OR (lifecycle_state = 'available'
                            AND finalizer_state = 'active'
                            AND observed_sha256 IS NOT NULL
                            AND last_ready_record_sha256 IS NOT NULL)
                        OR (lifecycle_state = 'deleting'
                            AND finalizer_state = 'releasing')
                        OR (lifecycle_state = 'deleted'
                            AND finalizer_state = 'released'
                            AND observed_sha256 IS NOT NULL)
                        OR (lifecycle_state = 'faulted'
                            AND finalizer_state IN (
                                'active', 'releasing', 'quarantined'
                            ))
                    )
                )
                """,
                """
                CREATE TABLE IF NOT EXISTS network_port_reservations (
                    id TEXT PRIMARY KEY,
                    project_uuid TEXT NOT NULL
                        REFERENCES projects(resource_uuid)
                        ON DELETE RESTRICT,
                    resource_uuid TEXT NOT NULL,
                    service_name TEXT NOT NULL,
                    generation INTEGER NOT NULL CHECK (
                        generation >= 1
                    ),
                    provider_id TEXT NOT NULL CHECK (
                        provider_id IN (
                            'apple-container-cli',
                            'apple-containerization'
                        )
                    ),
                    provider_generation INTEGER NOT NULL CHECK (
                        provider_generation >= 1
                    ),
                    fencing_token TEXT NOT NULL,
                    bind_address TEXT NOT NULL CHECK (
                        length(bind_address) BETWEEN 2 AND 45
                        AND bind_address NOT GLOB '*[^0-9A-Fa-f:.]*'
                    ),
                    host_port INTEGER NOT NULL CHECK (
                        host_port BETWEEN 1024 AND 65535
                    ),
                    container_port INTEGER NOT NULL CHECK (
                        container_port BETWEEN 1 AND 65535
                    ),
                    protocol TEXT NOT NULL CHECK (
                        protocol IN ('tcp', 'udp')
                    ),
                    allocation_kind TEXT NOT NULL CHECK (
                        allocation_kind IN ('fixed', 'dynamic')
                    ),
                    desired_sha256 TEXT NOT NULL,
                    observed_sha256 TEXT,
                    lifecycle_state TEXT NOT NULL CHECK (
                        lifecycle_state IN (
                            'reserved', 'active', 'releasing',
                            'released', 'faulted'
                        )
                    ),
                    finalizer_state TEXT NOT NULL CHECK (
                        finalizer_state IN (
                            'active', 'releasing', 'released',
                            'quarantined'
                        )
                    ),
                    operation_group_id TEXT NOT NULL
                        REFERENCES operation_groups(id)
                        ON DELETE RESTRICT,
                    created_at TEXT NOT NULL,
                    updated_at TEXT NOT NULL,
                    CHECK (
                        length(id) = 36
                        AND substr(id, 9, 1) = '-'
                        AND substr(id, 14, 1) = '-'
                        AND substr(id, 19, 1) = '-'
                        AND substr(id, 24, 1) = '-'
                        AND replace(id, '-', '')
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        length(project_uuid) = 36
                        AND substr(project_uuid, 9, 1) = '-'
                        AND substr(project_uuid, 14, 1) = '-'
                        AND substr(project_uuid, 19, 1) = '-'
                        AND substr(project_uuid, 24, 1) = '-'
                        AND replace(project_uuid, '-', '')
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        length(resource_uuid) = 36
                        AND substr(resource_uuid, 9, 1) = '-'
                        AND substr(resource_uuid, 14, 1) = '-'
                        AND substr(resource_uuid, 19, 1) = '-'
                        AND substr(resource_uuid, 24, 1) = '-'
                        AND replace(resource_uuid, '-', '')
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        length(fencing_token) = 36
                        AND substr(fencing_token, 9, 1) = '-'
                        AND substr(fencing_token, 14, 1) = '-'
                        AND substr(fencing_token, 19, 1) = '-'
                        AND substr(fencing_token, 24, 1) = '-'
                        AND replace(fencing_token, '-', '')
                            NOT GLOB '*[^0-9a-f]*'
                    ),
                    CHECK (
                        length(service_name) BETWEEN 1 AND 255
                        AND service_name NOT GLOB '*[^ -~]*'
                    ),
                    CHECK (
                        allocation_kind != 'dynamic'
                        OR host_port BETWEEN 49152 AND 65535
                    ),
                    CHECK (
                        length(desired_sha256) = 64
                        AND desired_sha256
                            NOT GLOB '*[^0-9a-f]*'
                        AND (
                            observed_sha256 IS NULL
                            OR (
                                length(observed_sha256) = 64
                                AND observed_sha256
                                    NOT GLOB '*[^0-9a-f]*'
                            )
                        )
                    ),
                    CHECK (
                        (lifecycle_state = 'reserved'
                            AND finalizer_state = 'active'
                            AND observed_sha256 IS NULL)
                        OR (lifecycle_state = 'active'
                            AND finalizer_state = 'active'
                            AND observed_sha256 IS NOT NULL)
                        OR (lifecycle_state = 'releasing'
                            AND finalizer_state = 'releasing')
                        OR (lifecycle_state = 'released'
                            AND finalizer_state = 'released'
                            AND observed_sha256 IS NOT NULL)
                        OR (lifecycle_state = 'faulted'
                            AND finalizer_state IN (
                                'active', 'releasing', 'quarantined'
                            ))
                    ),
                    CHECK (
                        created_at != '' AND updated_at != ''
                        AND julianday(created_at) IS NOT NULL
                        AND julianday(updated_at) IS NOT NULL
                        AND julianday(updated_at)
                            >= julianday(created_at)
                    )
                )
                """,
                """
                CREATE TABLE IF NOT EXISTS network_certificates (
                    id TEXT PRIMARY KEY, project_uuid TEXT NOT NULL REFERENCES projects(resource_uuid) ON DELETE RESTRICT,
                    manifest_name TEXT NOT NULL, generation INTEGER NOT NULL CHECK (generation >= 1), provider_id TEXT NOT NULL,
                    provider_generation INTEGER NOT NULL CHECK (provider_generation >= 1), fencing_token TEXT NOT NULL,
                    source_kind TEXT NOT NULL CHECK (source_kind IN ('imported','local-ca','provider')),
                    ownership_kind TEXT NOT NULL CHECK (ownership_kind IN ('external','managed')),
                    leaf_sha256 TEXT NOT NULL, issuer_sha256 TEXT,
                    san_json TEXT NOT NULL, eku_json TEXT NOT NULL, not_before TEXT NOT NULL, not_after TEXT NOT NULL,
                    status TEXT NOT NULL CHECK (status IN ('creating','available','revoking','revoked','released','faulted')),
                    revocation_status TEXT NOT NULL CHECK (revocation_status IN ('unknown','good','revoked','not-applicable')),
                    status_checked_at TEXT, desired_sha256 TEXT NOT NULL, observed_sha256 TEXT,
                    lifecycle_state TEXT NOT NULL CHECK (lifecycle_state IN ('creating','available','deleting','deleted','faulted')),
                    finalizer_state TEXT NOT NULL CHECK (finalizer_state IN ('pending','active','releasing','released','quarantined')),
                    prior_leaf_sha256 TEXT,
                    operation_group_id TEXT NOT NULL REFERENCES operation_groups(id) ON DELETE RESTRICT,
                    created_at TEXT NOT NULL, updated_at TEXT NOT NULL, UNIQUE(project_uuid, manifest_name),
                    CHECK (length(id) = 36 AND replace(id, '-', '') NOT GLOB '*[^0-9a-f]*'),
                    CHECK (length(project_uuid) = 36 AND replace(project_uuid, '-', '') NOT GLOB '*[^0-9a-f]*'),
                    CHECK (length(fencing_token) = 36 AND replace(fencing_token, '-', '') NOT GLOB '*[^0-9a-f]*'),
                    CHECK (length(manifest_name) BETWEEN 1 AND 63 AND manifest_name NOT GLOB '*[^a-z0-9-]*'),
                    CHECK (length(leaf_sha256) = 64 AND leaf_sha256 NOT GLOB '*[^0-9a-f]*'), CHECK (issuer_sha256 IS NULL OR (length(issuer_sha256) = 64 AND issuer_sha256 NOT GLOB '*[^0-9a-f]*')),
                    CHECK (prior_leaf_sha256 IS NULL OR (length(prior_leaf_sha256) = 64 AND prior_leaf_sha256 NOT GLOB '*[^0-9a-f]*')),
                    CHECK (length(desired_sha256) = 64 AND desired_sha256 NOT GLOB '*[^0-9a-f]*'), CHECK (observed_sha256 IS NULL OR (length(observed_sha256) = 64 AND observed_sha256 NOT GLOB '*[^0-9a-f]*')),
                    CHECK (json_valid(san_json) AND json_type(san_json) = 'array' AND length(san_json) <= 16384), CHECK (json_valid(eku_json) AND json_type(eku_json) = 'array' AND length(eku_json) <= 16384),
                    CHECK (julianday(not_before) IS NOT NULL AND julianday(not_after) IS NOT NULL AND julianday(not_after) > julianday(not_before)), CHECK (status_checked_at IS NULL OR julianday(status_checked_at) IS NOT NULL),
                    CHECK ((source_kind = 'imported' AND ownership_kind = 'external') OR (source_kind IN ('local-ca','provider') AND ownership_kind = 'managed')),
                    CHECK ((lifecycle_state = 'creating' AND finalizer_state = 'pending' AND status = 'creating' AND observed_sha256 IS NULL) OR (lifecycle_state = 'available' AND finalizer_state = 'active' AND status = 'available' AND observed_sha256 IS NOT NULL) OR (lifecycle_state = 'deleting' AND finalizer_state = 'releasing' AND ((ownership_kind = 'external' AND status = 'available') OR (ownership_kind = 'managed' AND status = 'revoking'))) OR (lifecycle_state = 'deleted' AND finalizer_state = 'released' AND ((ownership_kind = 'external' AND status = 'released') OR (ownership_kind = 'managed' AND status = 'revoked'))) OR (lifecycle_state = 'faulted' AND finalizer_state IN ('active','releasing','quarantined') AND status = 'faulted')),
                    CHECK (julianday(created_at) IS NOT NULL AND julianday(updated_at) IS NOT NULL AND julianday(updated_at) >= julianday(created_at))
                )
                """,
                """
                CREATE TABLE IF NOT EXISTS service_tunnel_sessions (
                    id TEXT PRIMARY KEY,
                    project_uuid TEXT NOT NULL REFERENCES projects(resource_uuid) ON DELETE RESTRICT,
                    peer_uuid TEXT NOT NULL,
                    generation INTEGER NOT NULL CHECK (generation >= 1),
                    provider_id TEXT NOT NULL,
                    provider_generation INTEGER NOT NULL CHECK (provider_generation >= 1),
                    fencing_token TEXT NOT NULL,
                    operation_group_id TEXT NOT NULL REFERENCES operation_groups(id) ON DELETE RESTRICT,
                    desired_sha256 TEXT NOT NULL,
                    observed_sha256 TEXT,
                    route_json TEXT NOT NULL,
                    route_json_sha256 TEXT NOT NULL,
                    lifecycle_state TEXT NOT NULL CHECK (lifecycle_state IN ('intended','connecting','active','draining','closed','faulted')),
                    finalizer_state TEXT NOT NULL CHECK (finalizer_state IN ('pending','active','releasing','released','quarantined')),
                    selected_transport TEXT CHECK (selected_transport IS NULL OR selected_transport IN ('direct','relay')),
                    key_epoch INTEGER NOT NULL CHECK (key_epoch >= 1),
                    reconnect_attempt INTEGER NOT NULL CHECK (reconnect_attempt BETWEEN 0 AND 8),
                    created_at_ms INTEGER NOT NULL CHECK (created_at_ms >= 0),
                    updated_at_ms INTEGER NOT NULL CHECK (updated_at_ms >= created_at_ms),
                    CHECK (length(id) = 36 AND replace(id, '-', '') NOT GLOB '*[^0-9a-f]*'),
                    CHECK (length(project_uuid) = 36 AND replace(project_uuid, '-', '') NOT GLOB '*[^0-9a-f]*'),
                    CHECK (length(peer_uuid) = 36 AND replace(peer_uuid, '-', '') NOT GLOB '*[^0-9a-f]*'),
                    CHECK (length(fencing_token) = 36 AND replace(fencing_token, '-', '') NOT GLOB '*[^0-9a-f]*'),
                    CHECK (length(desired_sha256) = 64 AND desired_sha256 NOT GLOB '*[^0-9a-f]*'),
                    CHECK (observed_sha256 IS NULL OR (length(observed_sha256) = 64 AND observed_sha256 NOT GLOB '*[^0-9a-f]*')),
                    CHECK (json_valid(route_json) AND json_type(route_json) = 'object' AND length(route_json) <= 65536),
                    CHECK (length(route_json_sha256) = 64 AND route_json_sha256 NOT GLOB '*[^0-9a-f]*'),
                    CHECK (
                        (lifecycle_state = 'intended' AND finalizer_state = 'pending' AND observed_sha256 IS NULL)
                        OR (lifecycle_state = 'connecting' AND (
                            (finalizer_state = 'pending' AND observed_sha256 IS NULL)
                            OR (finalizer_state = 'active' AND observed_sha256 IS NOT NULL)
                        ))
                        OR (lifecycle_state = 'active' AND finalizer_state = 'active' AND observed_sha256 IS NOT NULL)
                        OR (lifecycle_state = 'draining' AND finalizer_state = 'releasing')
                        OR (lifecycle_state = 'closed' AND finalizer_state = 'released' AND observed_sha256 IS NOT NULL)
                        OR (lifecycle_state = 'faulted' AND finalizer_state = 'quarantined')
                    )
                )
                """,
                "CREATE INDEX IF NOT EXISTS network_resources_project_idx ON network_resources(project_uuid, lifecycle_state, name, id)",
                "CREATE INDEX IF NOT EXISTS network_resources_provider_idx ON network_resources(provider_id, runtime_name, lifecycle_state)",
                "CREATE INDEX IF NOT EXISTS network_resources_operation_idx ON network_resources(operation_group_id, updated_at)",
                "CREATE INDEX IF NOT EXISTS network_attachments_network_idx ON network_attachments(network_uuid, lifecycle_state, resource_uuid, id)",
                "CREATE INDEX IF NOT EXISTS network_attachments_resource_idx ON network_attachments(project_uuid, resource_uuid, lifecycle_state, network_uuid)",
                "CREATE INDEX IF NOT EXISTS network_attachments_operation_idx ON network_attachments(operation_group_id, updated_at)",
                "CREATE INDEX IF NOT EXISTS network_dns_instances_project_idx ON network_dns_instances(project_uuid, lifecycle_state, id)",
                "CREATE INDEX IF NOT EXISTS network_dns_instances_operation_idx ON network_dns_instances(operation_group_id, generation)",
                "CREATE INDEX IF NOT EXISTS network_certificates_project_idx ON network_certificates(project_uuid, lifecycle_state, manifest_name, id)",
                "CREATE INDEX IF NOT EXISTS network_certificates_provider_idx ON network_certificates(provider_id, provider_generation, lifecycle_state)",
                "CREATE INDEX IF NOT EXISTS network_certificates_operation_idx ON network_certificates(operation_group_id, generation)",
                "CREATE UNIQUE INDEX IF NOT EXISTS network_port_reservations_active_idx ON network_port_reservations(bind_address, host_port, protocol) WHERE lifecycle_state != 'released'",
                "CREATE INDEX IF NOT EXISTS network_port_reservations_project_idx ON network_port_reservations(project_uuid, lifecycle_state, service_name, host_port)",
                "CREATE INDEX IF NOT EXISTS network_port_reservations_resource_idx ON network_port_reservations(resource_uuid, lifecycle_state, host_port)",
                "CREATE INDEX IF NOT EXISTS network_port_reservations_operation_idx ON network_port_reservations(operation_group_id, updated_at)",
                "CREATE UNIQUE INDEX IF NOT EXISTS service_tunnel_active_peer_idx ON service_tunnel_sessions(project_uuid, peer_uuid) WHERE lifecycle_state != 'closed'",
                "CREATE INDEX IF NOT EXISTS service_tunnel_operation_idx ON service_tunnel_sessions(operation_group_id, generation)",
                "CREATE INDEX IF NOT EXISTS service_tunnel_recovery_idx ON service_tunnel_sessions(lifecycle_state, updated_at_ms)"
            ]
        ),
        SchemaMigration(
            version: 17,
            description: "Durable restart budgets, crash-loop holds, and attempt history",
            statements: [
                "ALTER TABLE restart_policy_state ADD COLUMN reason_class TEXT NOT NULL DEFAULT 'unknown' CHECK (reason_class IN ('process-exit','health-failure','runtime-failure','dependency-failure','operator-request','unknown'))",
                "ALTER TABLE restart_policy_state ADD COLUMN window_started_at TEXT CHECK (window_started_at IS NULL OR julianday(window_started_at) IS NOT NULL)",
                "ALTER TABLE restart_policy_state ADD COLUMN window_seconds INTEGER NOT NULL DEFAULT 300 CHECK (window_seconds BETWEEN 1 AND 86400)",
                "ALTER TABLE restart_policy_state ADD COLUMN initial_backoff_seconds INTEGER NOT NULL DEFAULT 60 CHECK (initial_backoff_seconds BETWEEN 1 AND 3600)",
                "ALTER TABLE restart_policy_state ADD COLUMN maximum_backoff_seconds INTEGER NOT NULL DEFAULT 300 CHECK (maximum_backoff_seconds BETWEEN 1 AND 86400)",
                "ALTER TABLE restart_policy_state ADD COLUMN jitter_seconds INTEGER NOT NULL DEFAULT 0 CHECK (jitter_seconds BETWEEN 0 AND 3600)",
                "ALTER TABLE restart_policy_state ADD COLUMN stable_run_seconds INTEGER NOT NULL DEFAULT 60 CHECK (stable_run_seconds BETWEEN 1 AND 86400)",
                "ALTER TABLE restart_policy_state ADD COLUMN stable_since TEXT CHECK (stable_since IS NULL OR julianday(stable_since) IS NOT NULL)",
                "ALTER TABLE restart_policy_state ADD COLUMN priority INTEGER NOT NULL DEFAULT 0 CHECK (priority BETWEEN -100 AND 100)",
                "ALTER TABLE restart_policy_state ADD COLUMN project_max_attempts INTEGER NOT NULL DEFAULT 10 CHECK (project_max_attempts BETWEEN 1 AND 1000)",
                "ALTER TABLE restart_policy_state ADD COLUMN project_window_seconds INTEGER NOT NULL DEFAULT 300 CHECK (project_window_seconds BETWEEN 1 AND 86400)",
                "ALTER TABLE restart_policy_state ADD COLUMN hold_token TEXT CHECK (hold_token IS NULL OR (length(hold_token) = 64 AND hold_token NOT GLOB '*[^0-9a-f]*'))",
                "ALTER TABLE restart_policy_state ADD COLUMN release_generation INTEGER NOT NULL DEFAULT 0 CHECK (release_generation >= 0)",
                "ALTER TABLE restart_policy_state ADD COLUMN policy_sha256 TEXT NOT NULL DEFAULT '0000000000000000000000000000000000000000000000000000000000000000' CHECK (length(policy_sha256) = 64 AND policy_sha256 NOT GLOB '*[^0-9a-f]*')",
                "UPDATE restart_policy_state SET window_started_at = last_failure_at WHERE window_started_at IS NULL AND last_failure_at IS NOT NULL",
                """
                CREATE TABLE restart_attempt_history (
                    id TEXT PRIMARY KEY,
                    project_id TEXT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
                    service_name TEXT NOT NULL,
                    reason_class TEXT NOT NULL CHECK (reason_class IN ('process-exit','health-failure','runtime-failure','dependency-failure','operator-request','unknown')),
                    decision TEXT NOT NULL CHECK (decision IN ('admitted','denied','hold','stable-reset','manual-release','failed')),
                    attempt_number INTEGER NOT NULL CHECK (attempt_number >= 0),
                    project_attempt_number INTEGER NOT NULL CHECK (project_attempt_number >= 0),
                    admitted INTEGER NOT NULL CHECK (admitted IN (0, 1)),
                    hold_token TEXT CHECK (hold_token IS NULL OR (length(hold_token) = 64 AND hold_token NOT GLOB '*[^0-9a-f]*')),
                    release_generation INTEGER NOT NULL CHECK (release_generation >= 0),
                    operation_id TEXT,
                    occurred_at TEXT NOT NULL CHECK (julianday(occurred_at) IS NOT NULL),
                    backoff_until TEXT CHECK (backoff_until IS NULL OR julianday(backoff_until) IS NOT NULL),
                    policy_sha256 TEXT NOT NULL CHECK (length(policy_sha256) = 64 AND policy_sha256 NOT GLOB '*[^0-9a-f]*'),
                    metadata_json_redacted TEXT NOT NULL CHECK (json_valid(metadata_json_redacted) AND json_type(metadata_json_redacted) = 'object' AND length(metadata_json_redacted) <= 65536),
                    CHECK (length(id) = 36 AND substr(id, 9, 1) = '-' AND substr(id, 14, 1) = '-' AND substr(id, 19, 1) = '-' AND substr(id, 24, 1) = '-' AND replace(id, '-', '') NOT GLOB '*[^0-9a-f]*'),
                    CHECK (length(service_name) BETWEEN 1 AND 255 AND service_name NOT GLOB '*[^ -~]*'),
                    CHECK ((admitted = 1 AND decision IN ('admitted','failed')) OR (admitted = 0 AND decision IN ('denied','hold','stable-reset','manual-release'))),
                    CHECK (decision NOT IN ('hold','manual-release') OR hold_token IS NOT NULL)
                )
                """,
                """
                CREATE TRIGGER restart_policy_state_budget_insert
                BEFORE INSERT ON restart_policy_state
                WHEN NEW.maximum_backoff_seconds < NEW.initial_backoff_seconds
                  OR NEW.jitter_seconds > NEW.initial_backoff_seconds
                BEGIN
                    SELECT RAISE(ABORT, 'invalid restart policy budget');
                END
                """,
                """
                CREATE TRIGGER restart_policy_state_budget_update
                BEFORE UPDATE ON restart_policy_state
                WHEN NEW.maximum_backoff_seconds < NEW.initial_backoff_seconds
                  OR NEW.jitter_seconds > NEW.initial_backoff_seconds
                BEGIN
                    SELECT RAISE(ABORT, 'invalid restart policy budget');
                END
                """,
                "CREATE INDEX restart_attempt_history_project_idx ON restart_attempt_history(project_id, occurred_at, id)",
                "CREATE INDEX restart_attempt_history_workload_idx ON restart_attempt_history(project_id, service_name, occurred_at, id)",
                "CREATE INDEX restart_attempt_history_operation_idx ON restart_attempt_history(operation_id) WHERE operation_id IS NOT NULL"
            ]
        ),
        SchemaMigration(
          version: 18,
          description:
            "Persistent local control identities, sessions, revocations, and request foundations",
          statements: [
            """
            CREATE TABLE peer_identities (
                subject_id TEXT PRIMARY KEY,
                user_id INTEGER NOT NULL CHECK (user_id >= 0),
                signing_identifier TEXT NOT NULL CHECK (length(signing_identifier) BETWEEN 1 AND 128 AND signing_identifier NOT GLOB '*[^ -~]*'),
                team_identifier TEXT,
                code_directory_hash TEXT NOT NULL CHECK (length(code_directory_hash) IN (40, 64) AND code_directory_hash NOT GLOB '*[^0-9a-f]*'),
                validation_mode TEXT NOT NULL CHECK (validation_mode IN ('installedRequirement','pinnedAdHoc')),
                generation INTEGER NOT NULL CHECK (generation >= 1),
                credential_id TEXT,
                credential_public_key_base64 TEXT,
                declared_by_subject_id TEXT NOT NULL REFERENCES peer_identities(subject_id) ON DELETE RESTRICT DEFERRABLE INITIALLY DEFERRED,
                declared_at TEXT NOT NULL CHECK (julianday(declared_at) IS NOT NULL),
                credential_expires_at TEXT CHECK (credential_expires_at IS NULL OR julianday(credential_expires_at) IS NOT NULL),
                revoked_at TEXT CHECK (revoked_at IS NULL OR julianday(revoked_at) IS NOT NULL),
                updated_at TEXT NOT NULL CHECK (julianday(updated_at) IS NOT NULL),
                CHECK (length(subject_id) BETWEEN 1 AND 128 AND subject_id NOT GLOB '*[^ -~]*'),
                CHECK (length(declared_by_subject_id) BETWEEN 1 AND 128 AND declared_by_subject_id NOT GLOB '*[^ -~]*'),
                CHECK ((credential_id IS NULL AND credential_public_key_base64 IS NULL) OR (credential_id IS NOT NULL AND credential_public_key_base64 IS NOT NULL)),
                CHECK (credential_id IS NULL OR (length(credential_id) BETWEEN 1 AND 128 AND credential_id NOT GLOB '*[^ -~]*')),
                CHECK (credential_public_key_base64 IS NULL OR length(credential_public_key_base64) BETWEEN 1 AND 512),
                CHECK ((validation_mode = 'installedRequirement' AND team_identifier IS NOT NULL AND length(team_identifier) = 10 AND team_identifier NOT GLOB '*[^A-Z0-9]*') OR (validation_mode = 'pinnedAdHoc' AND team_identifier IS NULL)),
                CHECK (credential_expires_at IS NULL OR julianday(credential_expires_at) > julianday(declared_at))
            )
            """,
            """
            CREATE TABLE control_sessions (
                session_id TEXT PRIMARY KEY,
                subject_id TEXT NOT NULL REFERENCES peer_identities(subject_id) ON DELETE RESTRICT,
                daemon_generation INTEGER NOT NULL CHECK (daemon_generation > 0),
                server_nonce_sha256 TEXT NOT NULL CHECK (length(server_nonce_sha256) = 64 AND server_nonce_sha256 NOT GLOB '*[^0-9a-f]*'),
                socket_device INTEGER NOT NULL CHECK (socket_device >= 0),
                socket_inode INTEGER NOT NULL CHECK (socket_inode > 0),
                euid INTEGER NOT NULL CHECK (euid >= 0),
                egid INTEGER NOT NULL CHECK (egid >= 0),
                pid INTEGER NOT NULL CHECK (pid > 0),
                pid_version INTEGER NOT NULL CHECK (pid_version >= 0),
                audit_session_id INTEGER NOT NULL CHECK (audit_session_id >= 0),
                code_directory_hash TEXT NOT NULL CHECK (length(code_directory_hash) IN (40, 64) AND code_directory_hash NOT GLOB '*[^0-9a-f]*'),
                credential_id TEXT,
                created_at TEXT NOT NULL CHECK (julianday(created_at) IS NOT NULL),
                expires_at TEXT NOT NULL CHECK (julianday(expires_at) IS NOT NULL),
                revoked_at TEXT CHECK (revoked_at IS NULL OR julianday(revoked_at) IS NOT NULL),
                updated_at TEXT NOT NULL CHECK (julianday(updated_at) IS NOT NULL),
                CHECK (length(session_id) BETWEEN 1 AND 128 AND session_id NOT GLOB '*[^ -~]*'),
                CHECK (credential_id IS NULL OR (length(credential_id) BETWEEN 1 AND 128 AND credential_id NOT GLOB '*[^ -~]*')),
                CHECK (julianday(expires_at) > julianday(created_at))
            )
            """,
            """
            CREATE TABLE identity_revocations (
                revocation_id TEXT PRIMARY KEY,
                target_kind TEXT NOT NULL CHECK (target_kind IN ('subject','credential','codeHash','session')),
                target_identifier TEXT NOT NULL,
                reason TEXT NOT NULL CHECK (length(reason) BETWEEN 1 AND 512 AND reason NOT GLOB '*[^ -~]*'),
                actor_subject_id TEXT NOT NULL REFERENCES peer_identities(subject_id) ON DELETE RESTRICT,
                revoked_at TEXT NOT NULL CHECK (julianday(revoked_at) IS NOT NULL),
                CHECK (length(revocation_id) BETWEEN 1 AND 128 AND revocation_id NOT GLOB '*[^ -~]*'),
                CHECK (length(target_identifier) BETWEEN 1 AND 128 AND target_identifier NOT GLOB '*[^ -~]*'),
                CHECK (target_kind != 'codeHash' OR (length(target_identifier) IN (40, 64) AND target_identifier NOT GLOB '*[^0-9a-f]*')),
                UNIQUE (target_kind, target_identifier)
            )
            """,
            """
            CREATE TABLE control_requests (
                request_id TEXT PRIMARY KEY,
                subject_id TEXT NOT NULL REFERENCES peer_identities(subject_id) ON DELETE RESTRICT,
                idempotency_key TEXT,
                request_digest_sha256 TEXT NOT NULL CHECK (length(request_digest_sha256) = 64 AND request_digest_sha256 NOT GLOB '*[^0-9a-f]*'),
                status TEXT NOT NULL CHECK (status IN ('accepted','completed','rejected','error')),
                operation_reference TEXT,
                response_json TEXT CHECK (response_json IS NULL OR (length(response_json) BETWEEN 2 AND 1048576 AND json_valid(response_json))),
                created_at TEXT NOT NULL CHECK (julianday(created_at) IS NOT NULL),
                updated_at TEXT NOT NULL CHECK (julianday(updated_at) IS NOT NULL),
                CHECK (length(request_id) BETWEEN 1 AND 128 AND request_id NOT GLOB '*[^ -~]*'),
                CHECK (idempotency_key IS NULL OR (length(idempotency_key) BETWEEN 1 AND 256 AND idempotency_key NOT GLOB '*[^ -~]*')),
                CHECK (operation_reference IS NULL OR (length(operation_reference) BETWEEN 1 AND 128 AND operation_reference NOT GLOB '*[^ -~]*'))
            )
            """,
            """
            CREATE TABLE idempotency_records (
                subject_id TEXT NOT NULL REFERENCES peer_identities(subject_id) ON DELETE RESTRICT,
                idempotency_key TEXT NOT NULL,
                request_id TEXT NOT NULL REFERENCES control_requests(request_id) ON DELETE RESTRICT,
                request_digest_sha256 TEXT NOT NULL CHECK (length(request_digest_sha256) = 64 AND request_digest_sha256 NOT GLOB '*[^0-9a-f]*'),
                status TEXT NOT NULL CHECK (status IN ('accepted','completed','rejected','error')),
                created_at TEXT NOT NULL CHECK (julianday(created_at) IS NOT NULL),
                expires_at TEXT NOT NULL CHECK (julianday(expires_at) IS NOT NULL),
                PRIMARY KEY (subject_id, idempotency_key),
                CHECK (length(idempotency_key) BETWEEN 1 AND 256 AND idempotency_key NOT GLOB '*[^ -~]*'),
                CHECK (julianday(expires_at) > julianday(created_at))
            )
            """,
            "CREATE INDEX peer_identities_code_hash_idx ON peer_identities(code_directory_hash, revoked_at, subject_id)",
            "CREATE UNIQUE INDEX peer_identities_active_code_idx ON peer_identities(user_id, code_directory_hash) WHERE revoked_at IS NULL",
            "CREATE UNIQUE INDEX peer_identities_active_credential_idx ON peer_identities(credential_id) WHERE credential_id IS NOT NULL AND revoked_at IS NULL",
            "CREATE INDEX control_sessions_subject_idx ON control_sessions(subject_id, revoked_at, expires_at, session_id)",
            "CREATE INDEX control_sessions_code_hash_idx ON control_sessions(code_directory_hash, revoked_at, session_id)",
            "CREATE INDEX identity_revocations_target_idx ON identity_revocations(target_kind, target_identifier, revoked_at)",
            "CREATE UNIQUE INDEX control_requests_subject_idempotency_idx ON control_requests(subject_id, idempotency_key) WHERE idempotency_key IS NOT NULL",
            "CREATE INDEX control_requests_subject_status_idx ON control_requests(subject_id, status, created_at, request_id)",
            "CREATE INDEX idempotency_records_request_idx ON idempotency_records(request_id)",
          ]
        ),
        SchemaMigration(
          version: 19,
          description: "Immutable tamper-evident audit segments, records, keys, and retention anchors",
          statements: [
            """
            CREATE TABLE audit_key_metadata (
                key_id TEXT PRIMARY KEY,
                generation INTEGER NOT NULL UNIQUE CHECK (generation > 0),
                algorithm TEXT NOT NULL CHECK (algorithm = 'p256-sha256'),
                public_key_x963_base64 TEXT NOT NULL CHECK (length(public_key_x963_base64) BETWEEN 1 AND 256),
                public_key_sha256 TEXT NOT NULL UNIQUE CHECK (length(public_key_sha256) = 64 AND public_key_sha256 NOT GLOB '*[^0-9a-f]*'),
                status TEXT NOT NULL CHECK (status IN ('pending','active','retired','revoked')),
                prior_key_id TEXT REFERENCES audit_key_metadata(key_id) ON DELETE RESTRICT,
                transition_signature_der_base64 TEXT,
                created_at TEXT NOT NULL CHECK (julianday(created_at) IS NOT NULL),
                retired_at TEXT CHECK (retired_at IS NULL OR julianday(retired_at) IS NOT NULL),
                revoked_at TEXT CHECK (revoked_at IS NULL OR julianday(revoked_at) IS NOT NULL),
                CHECK (length(key_id) BETWEEN 1 AND 128 AND key_id NOT GLOB '*[^ -~]*'),
                CHECK ((generation = 1 AND prior_key_id IS NULL AND transition_signature_der_base64 IS NULL) OR (generation > 1 AND prior_key_id IS NOT NULL AND length(transition_signature_der_base64) BETWEEN 1 AND 256)),
                CHECK ((status = 'retired' AND retired_at IS NOT NULL) OR status != 'retired'),
                CHECK ((status = 'revoked' AND revoked_at IS NOT NULL) OR status != 'revoked')
            )
            """,
            """
            CREATE TABLE audit_segments (
                segment_id TEXT PRIMARY KEY,
                ordinal INTEGER NOT NULL UNIQUE CHECK (ordinal > 0),
                first_sequence INTEGER NOT NULL UNIQUE CHECK (first_sequence > 0),
                last_sequence INTEGER NOT NULL UNIQUE CHECK (last_sequence >= first_sequence),
                record_count INTEGER NOT NULL CHECK (record_count > 0 AND record_count = last_sequence - first_sequence + 1),
                prior_segment_digest TEXT,
                first_record_digest TEXT NOT NULL CHECK (length(first_record_digest) = 71 AND first_record_digest GLOB 'sha256:*'),
                last_record_digest TEXT NOT NULL CHECK (length(last_record_digest) = 71 AND last_record_digest GLOB 'sha256:*'),
                segment_digest TEXT NOT NULL UNIQUE CHECK (length(segment_digest) = 71 AND segment_digest GLOB 'sha256:*'),
                signature_der_base64 TEXT NOT NULL CHECK (length(signature_der_base64) BETWEEN 1 AND 256),
                key_id TEXT NOT NULL REFERENCES audit_key_metadata(key_id) ON DELETE RESTRICT,
                status TEXT NOT NULL CHECK (status = 'sealed'),
                opened_at TEXT NOT NULL CHECK (julianday(opened_at) IS NOT NULL),
                sealed_at TEXT NOT NULL CHECK (julianday(sealed_at) IS NOT NULL),
                CHECK (length(segment_id) BETWEEN 1 AND 128 AND segment_id NOT GLOB '*[^ -~]*'),
                CHECK (prior_segment_digest IS NULL OR (length(prior_segment_digest) = 71 AND prior_segment_digest GLOB 'sha256:*')),
                CHECK (julianday(sealed_at) >= julianday(opened_at))
            )
            """,
            """
            CREATE TABLE audit_records (
                record_id TEXT PRIMARY KEY,
                segment_id TEXT NOT NULL REFERENCES audit_segments(segment_id) ON DELETE CASCADE,
                sequence INTEGER NOT NULL UNIQUE CHECK (sequence > 0),
                timestamp TEXT NOT NULL CHECK (julianday(timestamp) IS NOT NULL),
                previous_digest TEXT,
                subject_id TEXT NOT NULL,
                request_id TEXT,
                target TEXT,
                action TEXT NOT NULL CHECK (action IN ('request','authentication','authorization','admission','operation','effect','recovery','plugin','admin','export','retention')),
                outcome TEXT NOT NULL,
                reason_code TEXT NOT NULL,
                policy_ref TEXT,
                plan_ref TEXT,
                approval_ref TEXT,
                operation_ref TEXT,
                plugin_ref TEXT,
                payload_digest TEXT NOT NULL CHECK (length(payload_digest) = 71 AND payload_digest GLOB 'sha256:*'),
                record_digest TEXT NOT NULL UNIQUE CHECK (length(record_digest) = 71 AND record_digest GLOB 'sha256:*'),
                signing_key_id TEXT NOT NULL REFERENCES audit_key_metadata(key_id) ON DELETE RESTRICT,
                deduplication_key TEXT,
                canonical_json TEXT NOT NULL CHECK (json_valid(canonical_json) AND json_type(canonical_json) = 'object'),
                CHECK (length(record_id) BETWEEN 1 AND 128 AND record_id NOT GLOB '*[^ -~]*'),
                CHECK (length(subject_id) BETWEEN 1 AND 128),
                CHECK (request_id IS NULL OR length(request_id) BETWEEN 1 AND 128),
                CHECK (target IS NULL OR length(target) BETWEEN 1 AND 512),
                CHECK (length(outcome) BETWEEN 1 AND 128),
                CHECK (length(reason_code) BETWEEN 1 AND 128),
                CHECK (deduplication_key IS NULL OR (length(deduplication_key) BETWEEN 1 AND 256 AND deduplication_key NOT GLOB '*[^ -~]*')),
                CHECK (previous_digest IS NULL OR (length(previous_digest) = 71 AND previous_digest GLOB 'sha256:*'))
            )
            """,
            """
            CREATE TABLE audit_retention_anchors (
                checkpoint_id TEXT PRIMARY KEY,
                removed_through_segment_id TEXT NOT NULL,
                removed_through_ordinal INTEGER NOT NULL UNIQUE CHECK (removed_through_ordinal > 0),
                prior_anchor_digest TEXT NOT NULL CHECK (length(prior_anchor_digest) = 71 AND prior_anchor_digest GLOB 'sha256:*'),
                new_anchor_digest TEXT NOT NULL UNIQUE CHECK (length(new_anchor_digest) = 71 AND new_anchor_digest GLOB 'sha256:*'),
                approver TEXT NOT NULL CHECK (length(approver) BETWEEN 1 AND 128),
                reason TEXT NOT NULL CHECK (length(reason) BETWEEN 1 AND 512),
                timestamp TEXT NOT NULL CHECK (julianday(timestamp) IS NOT NULL),
                signature_der_base64 TEXT NOT NULL CHECK (length(signature_der_base64) BETWEEN 1 AND 256),
                key_id TEXT NOT NULL REFERENCES audit_key_metadata(key_id) ON DELETE RESTRICT,
                canonical_json TEXT NOT NULL CHECK (json_valid(canonical_json) AND json_type(canonical_json) = 'object'),
                CHECK (length(checkpoint_id) BETWEEN 1 AND 128 AND checkpoint_id NOT GLOB '*[^ -~]*'),
                CHECK (length(removed_through_segment_id) BETWEEN 1 AND 128 AND removed_through_segment_id NOT GLOB '*[^ -~]*')
            )
            """,
            "CREATE UNIQUE INDEX audit_key_metadata_active_idx ON audit_key_metadata(status) WHERE status = 'active'",
            "CREATE INDEX audit_segments_key_idx ON audit_segments(key_id, ordinal)",
            "CREATE INDEX audit_segments_prior_digest_idx ON audit_segments(prior_segment_digest, ordinal)",
            "CREATE INDEX audit_records_segment_idx ON audit_records(segment_id, sequence)",
            "CREATE INDEX audit_records_subject_idx ON audit_records(subject_id, timestamp, sequence)",
            "CREATE INDEX audit_records_request_idx ON audit_records(request_id, sequence) WHERE request_id IS NOT NULL",
            "CREATE UNIQUE INDEX audit_records_deduplication_idx ON audit_records(deduplication_key) WHERE deduplication_key IS NOT NULL",
            "CREATE INDEX audit_retention_key_idx ON audit_retention_anchors(key_id, removed_through_ordinal)",
          ]
        ),
        SchemaMigration(
          version: 20,
          description: "Least-privilege RBAC, admission policy, and workload profile authority",
          implementationRevision: "phase09-policy-profile-v1",
          statements: [
            """
            CREATE TABLE rbac_roles (
                role_id TEXT PRIMARY KEY,
                built_in INTEGER NOT NULL CHECK (built_in IN (0, 1)),
                rules_json TEXT NOT NULL CHECK (json_valid(rules_json) AND json_type(rules_json) = 'array' AND length(rules_json) BETWEEN 2 AND 262144),
                generation INTEGER NOT NULL CHECK (generation >= 1),
                created_by_subject_id TEXT REFERENCES peer_identities(subject_id) ON DELETE RESTRICT,
                created_at TEXT NOT NULL CHECK (julianday(created_at) IS NOT NULL),
                updated_at TEXT NOT NULL CHECK (julianday(updated_at) IS NOT NULL),
                CHECK (length(role_id) BETWEEN 1 AND 128 AND role_id NOT GLOB '*[^ -~]*'),
                CHECK ((built_in = 1 AND created_by_subject_id IS NULL) OR (built_in = 0 AND created_by_subject_id IS NOT NULL)),
                CHECK (julianday(updated_at) >= julianday(created_at))
            )
            """,
            """
            CREATE TABLE rbac_bindings (
                binding_id TEXT PRIMARY KEY,
                subject_id TEXT NOT NULL REFERENCES peer_identities(subject_id) ON DELETE RESTRICT,
                role_id TEXT NOT NULL REFERENCES rbac_roles(role_id) ON DELETE RESTRICT,
                scope_kind TEXT NOT NULL CHECK (scope_kind IN ('global','project','resource')),
                scope_identifier TEXT,
                created_by_subject_id TEXT NOT NULL REFERENCES peer_identities(subject_id) ON DELETE RESTRICT,
                generation INTEGER NOT NULL CHECK (generation >= 1),
                created_at TEXT NOT NULL CHECK (julianday(created_at) IS NOT NULL),
                updated_at TEXT NOT NULL CHECK (julianday(updated_at) IS NOT NULL),
                CHECK (length(binding_id) BETWEEN 1 AND 128 AND binding_id NOT GLOB '*[^ -~]*'),
                CHECK ((scope_kind = 'global' AND scope_identifier IS NULL) OR (scope_kind != 'global' AND scope_identifier IS NOT NULL AND length(scope_identifier) BETWEEN 1 AND 128 AND scope_identifier NOT GLOB '*[^ -~]*')),
                CHECK (julianday(updated_at) >= julianday(created_at)),
                UNIQUE (subject_id, role_id, scope_kind, scope_identifier)
            )
            """,
            """
            CREATE TABLE rbac_delegations (
                delegation_id TEXT PRIMARY KEY,
                delegator_subject_id TEXT NOT NULL REFERENCES peer_identities(subject_id) ON DELETE RESTRICT,
                delegate_subject_id TEXT NOT NULL REFERENCES peer_identities(subject_id) ON DELETE RESTRICT,
                role_ids_json TEXT NOT NULL CHECK (json_valid(role_ids_json) AND json_type(role_ids_json) = 'array' AND length(role_ids_json) BETWEEN 2 AND 65536),
                delegated_rules_json TEXT NOT NULL CHECK (json_valid(delegated_rules_json) AND json_type(delegated_rules_json) = 'array' AND length(delegated_rules_json) BETWEEN 2 AND 262144),
                scope_kind TEXT NOT NULL CHECK (scope_kind IN ('global','project','resource')),
                scope_identifier TEXT,
                expires_at TEXT NOT NULL CHECK (julianday(expires_at) IS NOT NULL),
                revoked_at TEXT CHECK (revoked_at IS NULL OR julianday(revoked_at) IS NOT NULL),
                generation INTEGER NOT NULL CHECK (generation >= 1),
                created_at TEXT NOT NULL CHECK (julianday(created_at) IS NOT NULL),
                updated_at TEXT NOT NULL CHECK (julianday(updated_at) IS NOT NULL),
                CHECK (length(delegation_id) BETWEEN 1 AND 128 AND delegation_id NOT GLOB '*[^ -~]*'),
                CHECK (delegator_subject_id != delegate_subject_id),
                CHECK (json_array_length(role_ids_json) > 0 OR json_array_length(delegated_rules_json) > 0),
                CHECK ((scope_kind = 'global' AND scope_identifier IS NULL) OR (scope_kind != 'global' AND scope_identifier IS NOT NULL AND length(scope_identifier) BETWEEN 1 AND 128 AND scope_identifier NOT GLOB '*[^ -~]*')),
                CHECK (julianday(expires_at) > julianday(created_at)),
                CHECK (revoked_at IS NULL OR julianday(revoked_at) >= julianday(created_at)),
                CHECK (julianday(updated_at) >= julianday(created_at))
            )
            """,
            """
            CREATE TABLE admission_policies (
                policy_id TEXT PRIMARY KEY,
                version INTEGER NOT NULL CHECK (version >= 1),
                source_kind TEXT NOT NULL CHECK (source_kind IN ('built-in','extension')),
                stage TEXT NOT NULL CHECK (stage IN ('builtInMutation','extensionMutation','builtInValidation','extensionValidation')),
                failure_policy TEXT NOT NULL CHECK (failure_policy IN ('deny','ignore')),
                advisory INTEGER NOT NULL CHECK (advisory IN (0, 1)),
                mutating INTEGER NOT NULL CHECK (mutating IN (0, 1)),
                document_json TEXT NOT NULL CHECK (json_valid(document_json) AND json_type(document_json) = 'object' AND length(document_json) BETWEEN 2 AND 1048576),
                document_sha256 TEXT NOT NULL CHECK (length(document_sha256) = 64 AND document_sha256 NOT GLOB '*[^0-9a-f]*'),
                enabled INTEGER NOT NULL CHECK (enabled IN (0, 1)),
                generation INTEGER NOT NULL CHECK (generation >= 1),
                created_by_subject_id TEXT NOT NULL REFERENCES peer_identities(subject_id) ON DELETE RESTRICT,
                created_at TEXT NOT NULL CHECK (julianday(created_at) IS NOT NULL),
                updated_at TEXT NOT NULL CHECK (julianday(updated_at) IS NOT NULL),
                CHECK (length(policy_id) BETWEEN 1 AND 128 AND policy_id NOT GLOB '*[^ -~]*'),
                CHECK (failure_policy != 'ignore' OR (source_kind = 'extension' AND stage = 'extensionValidation' AND advisory = 1 AND mutating = 0)),
                CHECK (julianday(updated_at) >= julianday(created_at))
            )
            """,
            """
            CREATE TABLE admission_exceptions (
                exception_id TEXT PRIMARY KEY,
                policy_id TEXT NOT NULL REFERENCES admission_policies(policy_id) ON DELETE RESTRICT,
                subject_id TEXT NOT NULL REFERENCES peer_identities(subject_id) ON DELETE RESTRICT,
                target TEXT NOT NULL CHECK (length(target) BETWEEN 1 AND 512 AND target NOT GLOB '*[^ -~]*'),
                plan_hash TEXT NOT NULL CHECK (length(plan_hash) = 64 AND plan_hash NOT GLOB '*[^0-9a-f]*'),
                approval_identity TEXT NOT NULL CHECK (length(approval_identity) BETWEEN 1 AND 128 AND approval_identity NOT GLOB '*[^ -~]*'),
                expires_at TEXT NOT NULL CHECK (julianday(expires_at) IS NOT NULL),
                created_by_subject_id TEXT NOT NULL REFERENCES peer_identities(subject_id) ON DELETE RESTRICT,
                generation INTEGER NOT NULL CHECK (generation >= 1),
                created_at TEXT NOT NULL CHECK (julianday(created_at) IS NOT NULL),
                updated_at TEXT NOT NULL CHECK (julianday(updated_at) IS NOT NULL),
                CHECK (length(exception_id) BETWEEN 1 AND 128 AND exception_id NOT GLOB '*[^ -~]*'),
                CHECK (julianday(expires_at) > julianday(created_at)),
                CHECK (julianday(updated_at) >= julianday(created_at)),
                UNIQUE (policy_id, subject_id, target, plan_hash)
            )
            """,
            """
            CREATE TABLE workload_profiles (
                profile_id TEXT PRIMARY KEY,
                version INTEGER NOT NULL CHECK (version = 1),
                parent_profile_id TEXT REFERENCES workload_profiles(profile_id) ON DELETE RESTRICT DEFERRABLE INITIALLY DEFERRED,
                profile_json TEXT NOT NULL CHECK (json_valid(profile_json) AND json_type(profile_json) = 'object' AND length(profile_json) BETWEEN 2 AND 1048576),
                profile_sha256 TEXT NOT NULL CHECK (length(profile_sha256) = 64 AND profile_sha256 NOT GLOB '*[^0-9a-f]*'),
                generation INTEGER NOT NULL CHECK (generation >= 1),
                created_by_subject_id TEXT NOT NULL REFERENCES peer_identities(subject_id) ON DELETE RESTRICT,
                created_at TEXT NOT NULL CHECK (julianday(created_at) IS NOT NULL),
                updated_at TEXT NOT NULL CHECK (julianday(updated_at) IS NOT NULL),
                CHECK (length(profile_id) BETWEEN 1 AND 128 AND profile_id NOT GLOB '*[^ -~]*'),
                CHECK (parent_profile_id IS NULL OR parent_profile_id != profile_id),
                CHECK (julianday(updated_at) >= julianday(created_at))
            )
            """,
            """
            CREATE TRIGGER rbac_builtin_role_update
            BEFORE UPDATE ON rbac_roles WHEN OLD.built_in = 1
            BEGIN SELECT RAISE(ABORT, 'built-in RBAC roles are immutable'); END
            """,
            """
            CREATE TRIGGER rbac_builtin_role_delete
            BEFORE DELETE ON rbac_roles WHEN OLD.built_in = 1
            BEGIN SELECT RAISE(ABORT, 'built-in RBAC roles are immutable'); END
            """,
            """
            CREATE TRIGGER rbac_last_owner_delete
            BEFORE DELETE ON rbac_bindings
            WHEN OLD.role_id = 'owner' AND OLD.scope_kind = 'global'
              AND (SELECT COUNT(*) FROM rbac_bindings WHERE role_id = 'owner' AND scope_kind = 'global') <= 1
            BEGIN SELECT RAISE(ABORT, 'at least one global owner is required'); END
            """,
            """
            CREATE TRIGGER rbac_delegation_owner_insert
            BEFORE INSERT ON rbac_delegations
            WHEN EXISTS (SELECT 1 FROM json_each(NEW.role_ids_json) WHERE value = 'owner')
            BEGIN SELECT RAISE(ABORT, 'owner role cannot be delegated'); END
            """,
            """
            CREATE TRIGGER rbac_delegation_owner_update
            BEFORE UPDATE ON rbac_delegations
            WHEN EXISTS (SELECT 1 FROM json_each(NEW.role_ids_json) WHERE value = 'owner')
            BEGIN SELECT RAISE(ABORT, 'owner role cannot be delegated'); END
            """,
            """
            CREATE TRIGGER rbac_owner_binding_update
            BEFORE UPDATE ON rbac_bindings
            WHEN OLD.role_id = 'owner' AND OLD.scope_kind = 'global'
            BEGIN SELECT RAISE(ABORT, 'global owner bindings are replaced atomically, not updated'); END
            """,
            "CREATE INDEX rbac_roles_builtin_idx ON rbac_roles(built_in, role_id)",
            "CREATE INDEX rbac_bindings_subject_idx ON rbac_bindings(subject_id, scope_kind, scope_identifier, role_id)",
            "CREATE INDEX rbac_bindings_role_idx ON rbac_bindings(role_id, scope_kind, scope_identifier, subject_id)",
            "CREATE UNIQUE INDEX rbac_bindings_identity_idx ON rbac_bindings(subject_id, role_id, scope_kind, IFNULL(scope_identifier, ''))",
            "CREATE INDEX rbac_delegations_delegate_idx ON rbac_delegations(delegate_subject_id, revoked_at, expires_at, delegation_id)",
            "CREATE INDEX rbac_delegations_delegator_idx ON rbac_delegations(delegator_subject_id, revoked_at, expires_at, delegation_id)",
            "CREATE INDEX admission_policies_active_idx ON admission_policies(enabled, stage, policy_id)",
            "CREATE INDEX admission_exceptions_lookup_idx ON admission_exceptions(policy_id, subject_id, target, expires_at)",
            "CREATE INDEX workload_profiles_parent_idx ON workload_profiles(parent_profile_id, profile_id)",
            "CREATE UNIQUE INDEX workload_profiles_digest_idx ON workload_profiles(profile_sha256)",
          ]
        ),
        SchemaMigration(
          version: 21,
          description: "Immutable plugin packages, provenance, grants, activation, revocation, quarantine, and rollback authority",
          implementationRevision: "phase09-plugin-lifecycle-v1",
          statements: [
            """
            CREATE TABLE plugin_packages (
                package_digest TEXT PRIMARY KEY CHECK (length(package_digest) = 71 AND package_digest GLOB 'sha256:*' AND substr(package_digest, 8) NOT GLOB '*[^0-9a-f]*'),
                plugin_identifier TEXT NOT NULL CHECK (length(plugin_identifier) BETWEEN 1 AND 128 AND plugin_identifier NOT GLOB '*[^A-Za-z0-9._-]*'),
                package_version TEXT NOT NULL CHECK (length(package_version) BETWEEN 1 AND 64 AND package_version NOT GLOB '*[^A-Za-z0-9.+-]*'),
                hostwright_compatibility TEXT NOT NULL CHECK (length(hostwright_compatibility) BETWEEN 1 AND 256 AND hostwright_compatibility NOT GLOB '*[^ -~]*'),
                provider_kind TEXT NOT NULL CHECK (provider_kind IN ('wasi','xpc')),
                entrypoint TEXT NOT NULL CHECK (length(entrypoint) BETWEEN 1 AND 512 AND entrypoint NOT LIKE '/%' AND entrypoint != '..' AND entrypoint NOT LIKE '../%' AND entrypoint NOT LIKE '%/../%' AND entrypoint NOT LIKE '%/..'),
                artifact_digest TEXT NOT NULL CHECK (length(artifact_digest) = 71 AND artifact_digest GLOB 'sha256:*' AND substr(artifact_digest, 8) NOT GLOB '*[^0-9a-f]*'),
                manifest_json TEXT NOT NULL CHECK (json_valid(manifest_json) AND json_type(manifest_json) = 'object' AND length(manifest_json) BETWEEN 2 AND 1048576),
                manifest_digest TEXT NOT NULL UNIQUE CHECK (length(manifest_digest) = 71 AND manifest_digest GLOB 'sha256:*' AND substr(manifest_digest, 8) NOT GLOB '*[^0-9a-f]*'),
                cms_signature TEXT NOT NULL CHECK (length(cms_signature) BETWEEN 1 AND 1048576),
                signer_identifier TEXT NOT NULL CHECK (length(signer_identifier) BETWEEN 1 AND 256 AND signer_identifier NOT GLOB '*[^ -~]*'),
                storage_path TEXT NOT NULL CHECK (length(storage_path) BETWEEN 1 AND 4096 AND storage_path LIKE '/%' AND storage_path NOT LIKE '%/../%' AND storage_path NOT LIKE '%/..'),
                ownership_ledger_json TEXT NOT NULL CHECK (json_valid(ownership_ledger_json) AND json_type(ownership_ledger_json) = 'array' AND length(ownership_ledger_json) BETWEEN 2 AND 1048576),
                lifecycle_state TEXT NOT NULL CHECK (lifecycle_state IN ('discovered','verified','staged','active','rollback','quarantined','revoked','uninstalled')),
                generation INTEGER NOT NULL CHECK (generation >= 1),
                created_by_subject_id TEXT NOT NULL REFERENCES peer_identities(subject_id) ON DELETE RESTRICT,
                created_at TEXT NOT NULL CHECK (julianday(created_at) IS NOT NULL),
                updated_at TEXT NOT NULL CHECK (julianday(updated_at) IS NOT NULL),
                CHECK (julianday(updated_at) >= julianday(created_at)),
                UNIQUE (plugin_identifier, package_version)
            )
            """,
            """
            CREATE TABLE plugin_provenance (
                package_digest TEXT PRIMARY KEY REFERENCES plugin_packages(package_digest) ON DELETE RESTRICT,
                checksum TEXT NOT NULL CHECK (length(checksum) = 71 AND checksum GLOB 'sha256:*' AND substr(checksum, 8) NOT GLOB '*[^0-9a-f]*'),
                signature TEXT NOT NULL CHECK (length(signature) BETWEEN 1 AND 1048576),
                signer_identifier TEXT NOT NULL CHECK (length(signer_identifier) BETWEEN 1 AND 256 AND signer_identifier NOT GLOB '*[^ -~]*'),
                source_kind TEXT NOT NULL CHECK (source_kind IN ('localDirectory','httpsRegistry')),
                source_locator TEXT NOT NULL CHECK (length(source_locator) BETWEEN 1 AND 4096 AND source_locator NOT GLOB '*[^ -~]*'),
                canonical_json TEXT NOT NULL CHECK (json_valid(canonical_json) AND json_type(canonical_json) = 'object' AND length(canonical_json) BETWEEN 2 AND 1048576),
                verified_at TEXT NOT NULL CHECK (julianday(verified_at) IS NOT NULL),
                CHECK ((source_kind = 'localDirectory' AND source_locator LIKE '/%' AND source_locator NOT LIKE '%/../%' AND source_locator NOT LIKE '%/..') OR (source_kind = 'httpsRegistry' AND source_locator LIKE 'https://%'))
            )
            """,
            """
            CREATE TABLE plugin_grants (
                package_digest TEXT NOT NULL REFERENCES plugin_packages(package_digest) ON DELETE RESTRICT,
                capability TEXT NOT NULL CHECK (capability IN ('policy','observation','storage','network','diagnostics','scheduler','secret-metadata')),
                scope TEXT NOT NULL CHECK (length(scope) BETWEEN 1 AND 512 AND scope NOT GLOB '*[^ -~]*'),
                approved_by_subject_id TEXT NOT NULL REFERENCES peer_identities(subject_id) ON DELETE RESTRICT,
                approval_ref TEXT NOT NULL CHECK (length(approval_ref) BETWEEN 1 AND 128 AND approval_ref NOT GLOB '*[^ -~]*'),
                granted_at TEXT NOT NULL CHECK (julianday(granted_at) IS NOT NULL),
                revoked_at TEXT CHECK (revoked_at IS NULL OR julianday(revoked_at) IS NOT NULL),
                CHECK (revoked_at IS NULL OR julianday(revoked_at) >= julianday(granted_at)),
                PRIMARY KEY (package_digest, capability, scope)
            )
            """,
            """
            CREATE TABLE plugin_activations (
                plugin_identifier TEXT PRIMARY KEY CHECK (length(plugin_identifier) BETWEEN 1 AND 128 AND plugin_identifier NOT GLOB '*[^A-Za-z0-9._-]*'),
                active_package_digest TEXT NOT NULL REFERENCES plugin_packages(package_digest) ON DELETE RESTRICT,
                prior_package_digest TEXT REFERENCES plugin_packages(package_digest) ON DELETE RESTRICT,
                health_status TEXT NOT NULL CHECK (health_status IN ('pending','healthy','degraded','unhealthy','revoked')),
                health_detail_digest TEXT CHECK (health_detail_digest IS NULL OR (length(health_detail_digest) = 71 AND health_detail_digest GLOB 'sha256:*' AND substr(health_detail_digest, 8) NOT GLOB '*[^0-9a-f]*')),
                generation INTEGER NOT NULL CHECK (generation >= 1),
                activated_by_subject_id TEXT NOT NULL REFERENCES peer_identities(subject_id) ON DELETE RESTRICT,
                activated_at TEXT NOT NULL CHECK (julianday(activated_at) IS NOT NULL),
                updated_at TEXT NOT NULL CHECK (julianday(updated_at) IS NOT NULL),
                CHECK (prior_package_digest IS NULL OR prior_package_digest != active_package_digest),
                CHECK (julianday(updated_at) >= julianday(activated_at))
            )
            """,
            """
            CREATE TABLE plugin_revocations (
                revocation_id TEXT PRIMARY KEY CHECK (length(revocation_id) BETWEEN 1 AND 128 AND revocation_id NOT GLOB '*[^ -~]*'),
                target_kind TEXT NOT NULL CHECK (target_kind IN ('package','signer')),
                target_identifier TEXT NOT NULL CHECK (length(target_identifier) BETWEEN 1 AND 256 AND target_identifier NOT GLOB '*[^ -~]*'),
                reason TEXT NOT NULL CHECK (length(reason) BETWEEN 1 AND 1024),
                revoked_by_subject_id TEXT NOT NULL REFERENCES peer_identities(subject_id) ON DELETE RESTRICT,
                revoked_at TEXT NOT NULL CHECK (julianday(revoked_at) IS NOT NULL),
                UNIQUE (target_kind, target_identifier)
            )
            """,
            """
            CREATE TABLE plugin_quarantine (
                quarantine_id TEXT PRIMARY KEY CHECK (length(quarantine_id) BETWEEN 1 AND 128 AND quarantine_id NOT GLOB '*[^ -~]*'),
                package_digest TEXT NOT NULL REFERENCES plugin_packages(package_digest) ON DELETE RESTRICT,
                reason_code TEXT NOT NULL CHECK (length(reason_code) BETWEEN 1 AND 128 AND reason_code NOT GLOB '*[^ -~]*'),
                detail_digest TEXT NOT NULL CHECK (length(detail_digest) = 71 AND detail_digest GLOB 'sha256:*' AND substr(detail_digest, 8) NOT GLOB '*[^0-9a-f]*'),
                quarantined_by_subject_id TEXT NOT NULL REFERENCES peer_identities(subject_id) ON DELETE RESTRICT,
                quarantined_at TEXT NOT NULL CHECK (julianday(quarantined_at) IS NOT NULL),
                resolved_at TEXT CHECK (resolved_at IS NULL OR julianday(resolved_at) IS NOT NULL),
                CHECK (resolved_at IS NULL OR julianday(resolved_at) >= julianday(quarantined_at))
            )
            """,
            """
            CREATE TABLE plugin_rollback_state (
                operation_id TEXT PRIMARY KEY CHECK (length(operation_id) BETWEEN 1 AND 128 AND operation_id NOT GLOB '*[^ -~]*'),
                plugin_identifier TEXT NOT NULL CHECK (length(plugin_identifier) BETWEEN 1 AND 128 AND plugin_identifier NOT GLOB '*[^A-Za-z0-9._-]*'),
                from_package_digest TEXT REFERENCES plugin_packages(package_digest) ON DELETE RESTRICT,
                to_package_digest TEXT NOT NULL CHECK (length(to_package_digest) = 71 AND to_package_digest GLOB 'sha256:*' AND substr(to_package_digest, 8) NOT GLOB '*[^0-9a-f]*'),
                stage TEXT NOT NULL CHECK (stage IN ('intent','install-intent','rollback-intent','uninstall-intent','staged','health-check','activation','cleanup','recovery-success-audit','recovery-failure-audit','complete','failed','cancelled')),
                status TEXT NOT NULL CHECK (status IN ('pending','running','succeeded','failed','cancelled')),
                idempotency_key TEXT NOT NULL UNIQUE CHECK (length(idempotency_key) BETWEEN 1 AND 256 AND idempotency_key NOT GLOB '*[^ -~]*'),
                ownership_effects_json TEXT NOT NULL CHECK (json_valid(ownership_effects_json) AND json_type(ownership_effects_json) = 'array' AND length(ownership_effects_json) BETWEEN 2 AND 1048576),
                failure_reason_code TEXT CHECK (failure_reason_code IS NULL OR (length(failure_reason_code) BETWEEN 1 AND 128 AND failure_reason_code NOT GLOB '*[^ -~]*')),
                requested_by_subject_id TEXT NOT NULL REFERENCES peer_identities(subject_id) ON DELETE RESTRICT,
                generation INTEGER NOT NULL CHECK (generation >= 1),
                created_at TEXT NOT NULL CHECK (julianday(created_at) IS NOT NULL),
                updated_at TEXT NOT NULL CHECK (julianday(updated_at) IS NOT NULL),
                CHECK (from_package_digest IS NULL OR from_package_digest != to_package_digest),
                CHECK (julianday(updated_at) >= julianday(created_at))
            )
            """,
            """
            CREATE TRIGGER plugin_package_immutable_content
            BEFORE UPDATE OF plugin_identifier, package_version, hostwright_compatibility, provider_kind, entrypoint, artifact_digest, manifest_json, manifest_digest, cms_signature, signer_identifier, storage_path, ownership_ledger_json, created_by_subject_id, created_at ON plugin_packages
            BEGIN SELECT RAISE(ABORT, 'plugin package content and ownership are immutable'); END
            """,
            """
            CREATE TRIGGER plugin_provenance_immutable
            BEFORE UPDATE ON plugin_provenance
            BEGIN SELECT RAISE(ABORT, 'plugin provenance is immutable'); END
            """,
            """
            CREATE TRIGGER plugin_provenance_delete
            BEFORE DELETE ON plugin_provenance
            BEGIN SELECT RAISE(ABORT, 'plugin provenance is retained'); END
            """,
            """
            CREATE TRIGGER plugin_grant_delete
            BEFORE DELETE ON plugin_grants
            BEGIN SELECT RAISE(ABORT, 'plugin grants are revoked, not deleted'); END
            """,
            """
            CREATE TRIGGER plugin_active_package_match_insert
            BEFORE INSERT ON plugin_activations
            WHEN (SELECT plugin_identifier FROM plugin_packages WHERE package_digest = NEW.active_package_digest) != NEW.plugin_identifier
            BEGIN SELECT RAISE(ABORT, 'active plugin identifier does not match package'); END
            """,
            """
            CREATE TRIGGER plugin_active_package_match_update
            BEFORE UPDATE OF plugin_identifier, active_package_digest ON plugin_activations
            WHEN (SELECT plugin_identifier FROM plugin_packages WHERE package_digest = NEW.active_package_digest) != NEW.plugin_identifier
            BEGIN SELECT RAISE(ABORT, 'active plugin identifier does not match package'); END
            """,
            "CREATE INDEX plugin_packages_identifier_idx ON plugin_packages(plugin_identifier, package_version, package_digest)",
            "CREATE INDEX plugin_packages_state_idx ON plugin_packages(lifecycle_state, plugin_identifier, package_digest)",
            "CREATE INDEX plugin_provenance_signer_idx ON plugin_provenance(signer_identifier, package_digest)",
            "CREATE INDEX plugin_grants_capability_idx ON plugin_grants(capability, scope, package_digest)",
            "CREATE INDEX plugin_activations_digest_idx ON plugin_activations(active_package_digest, plugin_identifier)",
            "CREATE INDEX plugin_revocations_target_idx ON plugin_revocations(target_kind, target_identifier, revoked_at)",
            "CREATE INDEX plugin_quarantine_package_idx ON plugin_quarantine(package_digest, resolved_at, quarantined_at)",
            "CREATE INDEX plugin_rollback_operation_idx ON plugin_rollback_state(plugin_identifier, status, updated_at, operation_id)",
          ]
        ),
        SchemaMigration(
          version: 22,
          description:
            "One active installed control identity per user, team, and signing identifier",
          implementationRevision: "phase09-installed-identity-rotation-v1",
          statements: [
            """
            CREATE UNIQUE INDEX peer_identities_active_installed_bucket_idx
            ON peer_identities(user_id, team_identifier, signing_identifier)
            WHERE validation_mode = 'installedRequirement' AND revoked_at IS NULL
            """
          ]
        ),
        SchemaMigration(
          version: 23,
          description: "Durable scheduler node capacity, admission decisions, reservations, and fencing authority",
          implementationRevision: "phase10-scheduler-admission-v2",
          statements: [
            """
            CREATE TABLE scheduler_node_capacity_snapshots (
                node_uuid TEXT NOT NULL CHECK (
                    length(node_uuid) = 36
                    AND substr(node_uuid, 9, 1) = '-'
                    AND substr(node_uuid, 14, 1) = '-'
                    AND substr(node_uuid, 19, 1) = '-'
                    AND substr(node_uuid, 24, 1) = '-'
                    AND replace(lower(node_uuid), '-', '') NOT GLOB '*[^0-9a-f]*'
                ),
                capacity_json TEXT NOT NULL CHECK (
                    json_valid(capacity_json)
                    AND json_type(capacity_json) = 'object'
                    AND length(capacity_json) BETWEEN 2 AND 1048576
                ),
                capacity_digest TEXT NOT NULL CHECK (
                    length(capacity_digest) = 64
                    AND capacity_digest NOT GLOB '*[^0-9a-f]*'
                ),
                generation INTEGER NOT NULL CHECK (generation >= 1),
                observed_at TEXT NOT NULL CHECK (julianday(observed_at) IS NOT NULL),
                updated_at TEXT NOT NULL CHECK (julianday(updated_at) IS NOT NULL),
                PRIMARY KEY (node_uuid, generation),
                CHECK (julianday(updated_at) >= julianday(observed_at))
            )
            """,
            """
            CREATE TABLE scheduler_fence_state (
                node_uuid TEXT PRIMARY KEY,
                node_epoch INTEGER NOT NULL CHECK (node_epoch >= 1),
                next_reservation_sequence INTEGER NOT NULL CHECK (
                    next_reservation_sequence >= 1
                ),
                updated_at TEXT NOT NULL CHECK (julianday(updated_at) IS NOT NULL),
                recovery_evidence_digest TEXT CHECK (
                    recovery_evidence_digest IS NULL
                    OR (
                        length(recovery_evidence_digest) = 64
                        AND recovery_evidence_digest NOT GLOB '*[^0-9a-f]*'
                    )
                ),
                recovery_evidence_at TEXT CHECK (
                    recovery_evidence_at IS NULL
                    OR julianday(recovery_evidence_at) IS NOT NULL
                ),
                CHECK (
                    (recovery_evidence_digest IS NULL
                        AND recovery_evidence_at IS NULL)
                    OR (recovery_evidence_digest IS NOT NULL
                        AND recovery_evidence_at IS NOT NULL
                        AND julianday(recovery_evidence_at)
                            >= julianday(updated_at))
                )
            )
            """,
            """
            CREATE TABLE scheduler_decisions (
                decision_id TEXT PRIMARY KEY CHECK (
                    length(decision_id) = 36
                    AND substr(decision_id, 9, 1) = '-'
                    AND substr(decision_id, 14, 1) = '-'
                    AND substr(decision_id, 19, 1) = '-'
                    AND substr(decision_id, 24, 1) = '-'
                    AND replace(lower(decision_id), '-', '') NOT GLOB '*[^0-9a-f]*'
                ),
                project_uuid TEXT NOT NULL REFERENCES projects(resource_uuid) ON DELETE RESTRICT,
                input_digest TEXT NOT NULL CHECK (
                    length(input_digest) = 64
                    AND input_digest NOT GLOB '*[^0-9a-f]*'
                ),
                config_digest TEXT NOT NULL CHECK (
                    length(config_digest) = 64
                    AND config_digest NOT GLOB '*[^0-9a-f]*'
                ),
                profile_digest TEXT NOT NULL CHECK (
                    length(profile_digest) = 64
                    AND profile_digest NOT GLOB '*[^0-9a-f]*'
                ),
                lifecycle_plan_digest TEXT NOT NULL CHECK (
                    length(lifecycle_plan_digest) = 64
                    AND lifecycle_plan_digest NOT GLOB '*[^0-9a-f]*'
                ),
                decision_json TEXT NOT NULL CHECK (
                    json_valid(decision_json)
                    AND json_type(decision_json) = 'object'
                    AND length(decision_json) BETWEEN 2 AND 1048576
                ),
                workload_ids_json TEXT NOT NULL CHECK (
                    json_valid(workload_ids_json)
                    AND json_type(workload_ids_json) = 'array'
                    AND length(workload_ids_json) BETWEEN 2 AND 1048576
                ),
                workload_bindings_json TEXT NOT NULL CHECK (
                    json_valid(workload_bindings_json)
                    AND json_type(workload_bindings_json) = 'array'
                    AND length(workload_bindings_json) BETWEEN 2 AND 1048576
                ),
                created_at TEXT NOT NULL CHECK (julianday(created_at) IS NOT NULL),
                updated_at TEXT NOT NULL CHECK (julianday(updated_at) IS NOT NULL),
                artifact_digest TEXT NOT NULL CHECK (
                    length(artifact_digest) = 64
                    AND artifact_digest NOT GLOB '*[^0-9a-f]*'
                ),
                CHECK (julianday(updated_at) >= julianday(created_at))
            )
            """,
            """
            CREATE TABLE scheduler_reservations (
                reservation_id TEXT PRIMARY KEY CHECK (
                    length(reservation_id) = 36
                    AND substr(reservation_id, 9, 1) = '-'
                    AND substr(reservation_id, 14, 1) = '-'
                    AND substr(reservation_id, 19, 1) = '-'
                    AND substr(reservation_id, 24, 1) = '-'
                    AND replace(lower(reservation_id), '-', '') NOT GLOB '*[^0-9a-f]*'
                ),
                decision_id TEXT NOT NULL REFERENCES scheduler_decisions(decision_id) ON DELETE RESTRICT,
                workload_uuid TEXT NOT NULL CHECK (
                    length(workload_uuid) = 36
                    AND substr(workload_uuid, 9, 1) = '-'
                    AND substr(workload_uuid, 14, 1) = '-'
                    AND substr(workload_uuid, 19, 1) = '-'
                    AND substr(workload_uuid, 24, 1) = '-'
                    AND replace(lower(workload_uuid), '-', '') NOT GLOB '*[^0-9a-f]*'
                ),
                node_uuid TEXT NOT NULL CHECK (
                    length(node_uuid) = 36
                    AND substr(node_uuid, 9, 1) = '-'
                    AND substr(node_uuid, 14, 1) = '-'
                    AND substr(node_uuid, 19, 1) = '-'
                    AND substr(node_uuid, 24, 1) = '-'
                    AND replace(lower(node_uuid), '-', '') NOT GLOB '*[^0-9a-f]*'
                ),
                resource_vector_json TEXT NOT NULL CHECK (
                    json_valid(resource_vector_json)
                    AND json_type(resource_vector_json) = 'object'
                    AND length(resource_vector_json) BETWEEN 2 AND 1048576
                ),
                capacity_digest TEXT NOT NULL CHECK (
                    length(capacity_digest) = 64
                    AND capacity_digest NOT GLOB '*[^0-9a-f]*'
                ),
                capacity_generation INTEGER NOT NULL CHECK (capacity_generation >= 1),
                input_digest TEXT NOT NULL CHECK (
                    length(input_digest) = 64 AND input_digest NOT GLOB '*[^0-9a-f]*'
                ),
                config_digest TEXT NOT NULL CHECK (
                    length(config_digest) = 64 AND config_digest NOT GLOB '*[^0-9a-f]*'
                ),
                profile_digest TEXT NOT NULL CHECK (
                    length(profile_digest) = 64 AND profile_digest NOT GLOB '*[^0-9a-f]*'
                ),
                lifecycle_plan_digest TEXT NOT NULL CHECK (
                    length(lifecycle_plan_digest) = 64
                    AND lifecycle_plan_digest NOT GLOB '*[^0-9a-f]*'
                ),
                owner_subject_id TEXT NOT NULL REFERENCES peer_identities(subject_id) ON DELETE RESTRICT,
                project_uuid TEXT NOT NULL REFERENCES projects(resource_uuid) ON DELETE RESTRICT,
                status TEXT NOT NULL CHECK (
                    status IN ('pending', 'committed', 'release-pending', 'fenced', 'released')
                ),
                created_at TEXT NOT NULL CHECK (julianday(created_at) IS NOT NULL),
                updated_at TEXT NOT NULL CHECK (julianday(updated_at) IS NOT NULL),
                expires_at TEXT NOT NULL CHECK (julianday(expires_at) IS NOT NULL),
                fencing_node_epoch INTEGER NOT NULL CHECK (fencing_node_epoch >= 1),
                fencing_reservation_sequence INTEGER NOT NULL CHECK (
                    fencing_reservation_sequence >= 1
                ),
                fence_evidence_digest TEXT CHECK (
                    fence_evidence_digest IS NULL
                    OR (length(fence_evidence_digest) = 64 AND fence_evidence_digest NOT GLOB '*[^0-9a-f]*')
                ),
                fence_evidence_at TEXT CHECK (
                    fence_evidence_at IS NULL OR julianday(fence_evidence_at) IS NOT NULL
                ),
                fence_evidence_node_epoch INTEGER CHECK (
                    fence_evidence_node_epoch IS NULL
                    OR fence_evidence_node_epoch >= 1
                ),
                fence_evidence_reservation_sequence INTEGER CHECK (
                    fence_evidence_reservation_sequence IS NULL
                    OR fence_evidence_reservation_sequence >= 1
                ),
                fence_evidence_reservation_id TEXT,
                fence_evidence_workload_uuid TEXT,
                release_evidence_kind TEXT CHECK (
                    release_evidence_kind IS NULL
                    OR release_evidence_kind IN ('runtime-absence', 'authoritative-fence')
                ),
                release_evidence_digest TEXT CHECK (
                    release_evidence_digest IS NULL
                    OR (length(release_evidence_digest) = 64 AND release_evidence_digest NOT GLOB '*[^0-9a-f]*')
                ),
                release_evidence_at TEXT CHECK (
                    release_evidence_at IS NULL OR julianday(release_evidence_at) IS NOT NULL
                ),
                release_evidence_node_epoch INTEGER CHECK (
                    release_evidence_node_epoch IS NULL
                    OR release_evidence_node_epoch >= 1
                ),
                release_evidence_reservation_sequence INTEGER CHECK (
                    release_evidence_reservation_sequence IS NULL
                    OR release_evidence_reservation_sequence >= 1
                ),
                release_evidence_reservation_id TEXT,
                release_evidence_workload_uuid TEXT,
                UNIQUE (decision_id, workload_uuid),
                UNIQUE (node_uuid, fencing_reservation_sequence),
                CHECK (julianday(updated_at) >= julianday(created_at)),
                CHECK (julianday(expires_at) > julianday(created_at)),
                CHECK ((fence_evidence_digest IS NULL
                    AND fence_evidence_at IS NULL
                    AND fence_evidence_node_epoch IS NULL
                    AND fence_evidence_reservation_sequence IS NULL
                    AND fence_evidence_reservation_id IS NULL
                    AND fence_evidence_workload_uuid IS NULL)
                   OR (fence_evidence_digest IS NOT NULL
                    AND fence_evidence_at IS NOT NULL
                    AND fence_evidence_node_epoch IS NOT NULL
                    AND fence_evidence_reservation_sequence IS NOT NULL
                    AND fence_evidence_reservation_id IS NOT NULL
                    AND fence_evidence_workload_uuid IS NOT NULL)),
                CHECK (fence_evidence_at IS NULL OR (
                    julianday(fence_evidence_at) >= julianday(created_at)
                    AND (
                        (status = 'fenced'
                            AND julianday(fence_evidence_at)
                                = julianday(updated_at))
                        OR (status = 'released'
                            AND julianday(fence_evidence_at)
                                <= julianday(updated_at))
                    )
                )),
                CHECK (fence_evidence_at IS NULL
                    OR fence_evidence_reservation_sequence = fencing_reservation_sequence),
                CHECK (fence_evidence_at IS NULL
                    OR fence_evidence_node_epoch > fencing_node_epoch),
                CHECK (fence_evidence_at IS NULL
                    OR fence_evidence_reservation_id = reservation_id),
                CHECK (fence_evidence_at IS NULL
                    OR fence_evidence_workload_uuid = workload_uuid),
                CHECK ((release_evidence_kind IS NULL
                    AND release_evidence_digest IS NULL
                    AND release_evidence_at IS NULL
                    AND release_evidence_node_epoch IS NULL
                    AND release_evidence_reservation_sequence IS NULL
                    AND release_evidence_reservation_id IS NULL
                    AND release_evidence_workload_uuid IS NULL)
                   OR (release_evidence_kind = 'runtime-absence'
                    AND release_evidence_digest IS NOT NULL
                    AND release_evidence_at IS NOT NULL
                    AND release_evidence_node_epoch IS NULL
                    AND release_evidence_reservation_sequence IS NULL
                    AND release_evidence_reservation_id IS NULL
                    AND release_evidence_workload_uuid IS NULL)
                   OR (release_evidence_kind = 'authoritative-fence'
                    AND release_evidence_digest IS NOT NULL
                    AND release_evidence_at IS NOT NULL
                    AND release_evidence_node_epoch IS NOT NULL
                    AND release_evidence_reservation_sequence IS NOT NULL
                    AND release_evidence_reservation_id IS NOT NULL
                    AND release_evidence_workload_uuid IS NOT NULL)),
                CHECK (release_evidence_at IS NULL OR (
                    status = 'released'
                    AND julianday(release_evidence_at)
                        >= julianday(created_at)
                    AND julianday(release_evidence_at)
                        = julianday(updated_at)
                )),
                CHECK (fence_evidence_at IS NULL OR release_evidence_at IS NULL
                    OR julianday(fence_evidence_at) <= julianday(release_evidence_at)),
                CHECK (release_evidence_kind != 'authoritative-fence'
                    OR release_evidence_reservation_sequence = fencing_reservation_sequence),
                CHECK (release_evidence_kind != 'authoritative-fence'
                    OR release_evidence_node_epoch > fencing_node_epoch),
                CHECK (release_evidence_kind != 'authoritative-fence'
                    OR release_evidence_reservation_id = reservation_id),
                CHECK (release_evidence_kind != 'authoritative-fence'
                    OR release_evidence_workload_uuid = workload_uuid),
                CHECK (fence_evidence_at IS NULL OR release_evidence_kind != 'authoritative-fence'
                    OR (release_evidence_reservation_sequence = fence_evidence_reservation_sequence
                        AND release_evidence_reservation_id = fence_evidence_reservation_id
                        AND release_evidence_workload_uuid = fence_evidence_workload_uuid
                        AND release_evidence_node_epoch >= fence_evidence_node_epoch)),
                CHECK ((status = 'released' AND release_evidence_kind IS NOT NULL) OR (status != 'released' AND release_evidence_kind IS NULL)),
                FOREIGN KEY (node_uuid, capacity_generation)
                    REFERENCES scheduler_node_capacity_snapshots(node_uuid, generation)
                    ON DELETE RESTRICT
            )
            """,
            """
            CREATE TABLE scheduler_fairness_accounting (
                subject_id TEXT NOT NULL CHECK (length(subject_id) BETWEEN 1 AND 128),
                project_id TEXT NOT NULL CHECK (length(project_id) BETWEEN 1 AND 128),
                state_json TEXT NOT NULL CHECK (
                    json_valid(state_json)
                    AND json_type(state_json) = 'object'
                    AND length(state_json) BETWEEN 2 AND 1048576
                ),
                generation INTEGER NOT NULL CHECK (generation >= 1),
                updated_at TEXT NOT NULL CHECK (julianday(updated_at) IS NOT NULL),
                accounting_digest TEXT NOT NULL CHECK (
                    length(accounting_digest) = 64
                    AND accounting_digest NOT GLOB '*[^0-9a-f]*'
                ),
                PRIMARY KEY (subject_id, project_id)
            )
            """,
            """
            CREATE TABLE scheduler_disruption_budgets (
                budget_id TEXT NOT NULL CHECK (length(budget_id) BETWEEN 1 AND 128),
                project_id TEXT NOT NULL CHECK (length(project_id) BETWEEN 1 AND 128),
                remaining_victim_count INTEGER NOT NULL CHECK (remaining_victim_count >= 0),
                remaining_disruption_cost_basis_points INTEGER NOT NULL CHECK (
                    remaining_disruption_cost_basis_points >= 0
                ),
                generation INTEGER NOT NULL CHECK (generation >= 1),
                updated_at TEXT NOT NULL CHECK (julianday(updated_at) IS NOT NULL),
                budget_digest TEXT NOT NULL CHECK (
                    length(budget_digest) = 64
                    AND budget_digest NOT GLOB '*[^0-9a-f]*'
                ),
                PRIMARY KEY (budget_id, project_id)
            )
            """,
            """
            CREATE TABLE scheduler_preemption_intents (
                intent_id TEXT PRIMARY KEY CHECK (
                    length(intent_id) = 36
                    AND substr(intent_id, 9, 1) = '-'
                    AND substr(intent_id, 14, 1) = '-'
                    AND substr(intent_id, 19, 1) = '-'
                    AND substr(intent_id, 24, 1) = '-'
                    AND replace(lower(intent_id), '-', '') NOT GLOB '*[^0-9a-f]*'
                ),
                project_id TEXT NOT NULL CHECK (length(project_id) BETWEEN 1 AND 128),
                proposal_json TEXT NOT NULL CHECK (
                    json_valid(proposal_json)
                    AND json_type(proposal_json) = 'object'
                    AND length(proposal_json) BETWEEN 2 AND 1048576
                ),
                intent_digest TEXT NOT NULL CHECK (
                    length(intent_digest) = 64
                    AND intent_digest NOT GLOB '*[^0-9a-f]*'
                ),
                status TEXT NOT NULL CHECK (
                    status IN ('proposed', 'fence-pending', 'fenced', 'applied', 'recovered', 'rejected')
                ),
                created_at TEXT NOT NULL CHECK (julianday(created_at) IS NOT NULL),
                updated_at TEXT NOT NULL CHECK (julianday(updated_at) IS NOT NULL),
                record_digest TEXT NOT NULL CHECK (
                    length(record_digest) = 64
                    AND record_digest NOT GLOB '*[^0-9a-f]*'
                ),
                CHECK (julianday(updated_at) >= julianday(created_at))
            )
            """,
            """
            CREATE TABLE scheduler_host_pressure (
                node_uuid TEXT PRIMARY KEY CHECK (
                    length(node_uuid) = 36
                    AND substr(node_uuid, 9, 1) = '-'
                    AND substr(node_uuid, 14, 1) = '-'
                    AND substr(node_uuid, 19, 1) = '-'
                    AND substr(node_uuid, 24, 1) = '-'
                    AND replace(lower(node_uuid), '-', '') NOT GLOB '*[^0-9a-f]*'
                ),
                pressure TEXT NOT NULL CHECK (
                    pressure IN ('nominal', 'elevated', 'critical', 'unknown', 'unavailable')
                ),
                energy TEXT NOT NULL CHECK (
                    energy IN ('efficient', 'balanced', 'performance', 'constrained', 'unknown')
                ),
                generation INTEGER NOT NULL CHECK (generation >= 1),
                observed_at TEXT NOT NULL CHECK (julianday(observed_at) IS NOT NULL),
                evidence_digest TEXT NOT NULL CHECK (
                    length(evidence_digest) = 64
                    AND evidence_digest NOT GLOB '*[^0-9a-f]*'
                ),
                policy_state_json TEXT NOT NULL CHECK (
                    json_valid(policy_state_json)
                    AND json_type(policy_state_json) = 'object'
                    AND length(policy_state_json) BETWEEN 2 AND 16384
                    AND json_extract(policy_state_json, '$.version') = 1
                    AND json_type(json_extract(policy_state_json, '$.reasonCodes')) = 'array'
                    AND json_array_length(json_extract(policy_state_json, '$.reasonCodes')) BETWEEN 1 AND 64
                    AND json_type(json_extract(policy_state_json, '$.nextHysteresisState')) = 'object'
                ),
                record_digest TEXT NOT NULL CHECK (
                    length(record_digest) = 64
                    AND record_digest NOT GLOB '*[^0-9a-f]*'
                )
            )
            """,
            "CREATE INDEX scheduler_fairness_project_idx ON scheduler_fairness_accounting(project_id, subject_id)",
            "CREATE INDEX scheduler_disruption_budgets_project_idx ON scheduler_disruption_budgets(project_id, budget_id)",
            "CREATE INDEX scheduler_preemption_intents_project_idx ON scheduler_preemption_intents(project_id, intent_id)",
            "CREATE INDEX scheduler_host_pressure_generation_idx ON scheduler_host_pressure(generation, node_uuid)",
            "CREATE INDEX scheduler_node_capacity_generation_idx ON scheduler_node_capacity_snapshots(node_uuid, generation)",
            "CREATE INDEX scheduler_decisions_node_idx ON scheduler_decisions(project_uuid, decision_id)",
            "CREATE INDEX scheduler_decisions_workload_idx ON scheduler_decisions(project_uuid, input_digest, decision_id)",
            "CREATE UNIQUE INDEX scheduler_reservations_active_workload_idx ON scheduler_reservations(workload_uuid) WHERE status IN ('pending', 'committed', 'release-pending', 'fenced')",
            "CREATE INDEX scheduler_reservations_decision_idx ON scheduler_reservations(decision_id, reservation_id)",
            "CREATE INDEX scheduler_reservations_node_idx ON scheduler_reservations(node_uuid, reservation_id)",
            "CREATE INDEX scheduler_reservations_workload_idx ON scheduler_reservations(workload_uuid, reservation_id)",
          ]
        ),
        SchemaMigration(
            version: 24,
            description: "Dedicated accelerator authority journal and current indexes",
            legacyChecksums: [legacyV24AcceleratorChecksum],
            implementationRevision: "phase10-accelerator-authority-v1",
            statements: [
                """
                CREATE TABLE accelerator_state_journal (
                    id TEXT PRIMARY KEY CHECK (length(id) BETWEEN 1 AND 255),
                    timestamp TEXT NOT NULL CHECK (julianday(timestamp) IS NOT NULL),
                    severity TEXT NOT NULL CHECK (severity = 'info'),
                    type TEXT NOT NULL CHECK (type IN (
                        'accelerator.state.inventory',
                        'accelerator.state.claim',
                        'accelerator.state.reservation',
                        'accelerator.state.grant',
                        'accelerator.state.execution-request',
                        'accelerator.state.execution-result',
                        'accelerator.state.usage',
                        'accelerator.state.provenance',
                        'accelerator.state.cancellation',
                        'accelerator.state.revocation',
                        'accelerator.state.xpc-replay'
                    )),
                    source TEXT NOT NULL CHECK (source = 'accelerator-state-journal'),
                    project_id TEXT CHECK (
                        project_id IS NULL
                        OR (
                            length(project_id) BETWEEN 1 AND 256
                            AND project_id <> '__global__'
                            AND project_id NOT GLOB '*[^ -~]*'
                            AND instr(project_id, char(34)) = 0
                            AND instr(project_id, char(92)) = 0
                        )
                    ),
                    service_name TEXT,
                    runtime_adapter TEXT,
                    message TEXT NOT NULL CHECK (message = 'durable accelerator state append'),
                    payload_json_redacted TEXT NOT NULL CHECK (
                        json_valid(payload_json_redacted)
                        AND json_type(payload_json_redacted) = 'object'
                        AND length(payload_json_redacted) BETWEEN 2 AND 4194304
                        AND json_extract(payload_json_redacted, '$.envelopeVersion') = 1
                    )
                )
                """,
                """
                CREATE TABLE accelerator_state_current (
                    id TEXT PRIMARY KEY CHECK (length(id) BETWEEN 1 AND 255),
                    timestamp TEXT NOT NULL CHECK (julianday(timestamp) IS NOT NULL),
                    severity TEXT NOT NULL CHECK (severity = 'info'),
                    type TEXT NOT NULL CHECK (type IN (
                        'accelerator.state.inventory',
                        'accelerator.state.claim',
                        'accelerator.state.reservation',
                        'accelerator.state.grant',
                        'accelerator.state.execution-request',
                        'accelerator.state.execution-result',
                        'accelerator.state.usage',
                        'accelerator.state.provenance',
                        'accelerator.state.cancellation',
                        'accelerator.state.revocation',
                        'accelerator.state.xpc-replay'
                    )),
                    source TEXT NOT NULL CHECK (source = 'accelerator-state-journal'),
                    project_id TEXT CHECK (
                        project_id IS NULL
                        OR (
                            length(project_id) BETWEEN 1 AND 256
                            AND project_id <> '__global__'
                            AND project_id NOT GLOB '*[^ -~]*'
                            AND instr(project_id, char(34)) = 0
                            AND instr(project_id, char(92)) = 0
                        )
                    ),
                    service_name TEXT,
                    runtime_adapter TEXT,
                    message TEXT NOT NULL CHECK (message = 'durable accelerator state append'),
                    payload_json_redacted TEXT NOT NULL CHECK (
                        json_valid(payload_json_redacted)
                        AND json_type(payload_json_redacted) = 'object'
                        AND length(payload_json_redacted) BETWEEN 2 AND 4194304
                        AND json_extract(payload_json_redacted, '$.envelopeVersion') = 1
                    ),
                    record_id TEXT NOT NULL CHECK (length(record_id) BETWEEN 1 AND 128),
                    generation INTEGER NOT NULL CHECK (generation >= 1)
                )
                """,
                "CREATE INDEX accelerator_state_journal_type_id_idx ON accelerator_state_journal(type, id)",
                "CREATE UNIQUE INDEX accelerator_state_current_record_scope_idx "
                    + "ON accelerator_state_current(type, record_id, COALESCE(project_id, '__global__'))",
                "CREATE INDEX accelerator_state_current_generation_idx "
                    + "ON accelerator_state_current(type, project_id, generation, record_id)",
                "CREATE INDEX accelerator_state_current_record_idx "
                    + "ON accelerator_state_current(type, project_id, record_id)"
            ]
        ),
    ] + (latestSchemaVersion >= ClusterStateSchema.version ? [ClusterStateSchema.migration] : [])
}
