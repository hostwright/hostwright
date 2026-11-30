enum ClusterSupersededStopSchema {
    static let version = 26

    static let statements = [
        """
        CREATE TABLE cluster_superseded_stops (
            operation_uuid TEXT PRIMARY KEY NOT NULL REFERENCES cluster_operation_groups(cluster_operation_uuid),
            source_node_uuid TEXT NOT NULL REFERENCES cluster_nodes(node_uuid),
            project_uuid TEXT NOT NULL,
            assignment_uuid TEXT NOT NULL UNIQUE,
            generation INTEGER NOT NULL CHECK (generation > 0),
            fencing_token TEXT NOT NULL UNIQUE,
            manifest_sha256 TEXT NOT NULL CHECK (length(manifest_sha256) = 64 AND manifest_sha256 NOT GLOB '*[^0-9a-f]*'),
            placement_map_sha256 TEXT NOT NULL CHECK (length(placement_map_sha256) = 64 AND placement_map_sha256 NOT GLOB '*[^0-9a-f]*'),
            reservation_json TEXT NOT NULL CHECK (json_valid(reservation_json) AND json_type(reservation_json) = 'object'
                AND length(reservation_json) BETWEEN 1 AND 8192),
            stop_plan_sha256 TEXT CHECK (length(stop_plan_sha256) = 64 AND stop_plan_sha256 NOT GLOB '*[^0-9a-f]*'),
            state TEXT NOT NULL CHECK (state IN ('pending', 'completed', 'cancelled')),
            UNIQUE (source_node_uuid, project_uuid, generation)
        ) STRICT
        """,
        "CREATE INDEX cluster_superseded_stops_pending_idx ON cluster_superseded_stops(source_node_uuid, project_uuid) WHERE state = 'pending'"
    ]
}

enum ClusterWorkerRemovalSchema {
    static let version = 26
    static let statements = [
        """
        CREATE TABLE cluster_control_worker_removals (
            node_uuid TEXT PRIMARY KEY NOT NULL REFERENCES cluster_nodes(node_uuid),
            intent_json TEXT NOT NULL CHECK (length(intent_json) BETWEEN 1 AND 4096 AND json_valid(intent_json)),
            acknowledged_at_ms INTEGER CHECK (acknowledged_at_ms >= 0)
        ) STRICT
        """,
        """
        ALTER TABLE cluster_worker_reset ADD COLUMN removal_proof_sha256 TEXT
            CHECK (length(removal_proof_sha256) = 64 AND removal_proof_sha256 NOT GLOB '*[^0-9a-f]*')
        """
    ]

    static var isAvailable: Bool { MigrationRunner.latestSchemaVersion >= version }
}

enum ClusterRecoveryMigrations {
    static let migrations = [
        SchemaMigration(
            version: ClusterSupersededStopSchema.version,
            description: "Fenced placement replacement and worker removal recovery",
            implementationRevision: "cluster-replacement-removal-v1",
            statements: ClusterSupersededStopSchema.statements + ClusterWorkerRemovalSchema.statements
        ),
        ClusterAssignmentAuthoritySchema.migration,
        ClusterDisruptionPermitSchema.migration,
    ]

    static let tables = ["cluster_superseded_stops", "cluster_control_worker_removals"]
    static let indexes = ["cluster_superseded_stops_pending_idx"]
}
