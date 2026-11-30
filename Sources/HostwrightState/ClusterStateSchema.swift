import Foundation

enum ClusterStateSchema {
    static let version = 25

    static func backfillRoleDefaults(on connection: SQLiteConnection, migrationVersion: Int) throws {
        guard migrationVersion == version else { return }
        let timestamp = "2001-01-01T00:00:00Z"
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let previous = try RBACRepository.defaultRoles(timestamp: timestamp, clusterEnabled: false)
        let replacement = try RBACRepository.defaultRoles(timestamp: timestamp, clusterEnabled: true)
        for role in previous {
            let expected = String(decoding: try encoder.encode(role.rules), as: UTF8.self)
            guard try connection.query(
                "SELECT 1 FROM rbac_roles WHERE role_id = ? AND built_in = 1 AND generation = 1 AND rules_json = ?",
                bindings: [.text(role.roleID), .text(expected)]
            ) == [["1"]] else {
                throw StateStoreError.migrationFailed(
                    version: version, message: "Cluster permissions require the frozen predecessor default roles."
                )
            }
        }
        try connection.execute("DROP TRIGGER rbac_builtin_role_update")
        for role in replacement {
            let rules = String(decoding: try encoder.encode(role.rules), as: UTF8.self)
            try connection.run("UPDATE rbac_roles SET rules_json = ? WHERE role_id = ? AND built_in = 1",
                               bindings: [.text(rules), .text(role.roleID)])
        }
        try connection.execute("""
            CREATE TRIGGER rbac_builtin_role_update
            BEFORE UPDATE ON rbac_roles WHEN OLD.built_in = 1
            BEGIN SELECT RAISE(ABORT, 'built-in RBAC roles are immutable'); END
            """)
    }

    static let tables = [
        "cluster_identity",
        "cluster_nodes",
        "cluster_join_tokens",
        "cluster_enrollment_public_receipts",
        "cluster_assignments",
        "cluster_recovery_generation_floors",
        "cluster_recovery_worker_receipts",
        "cluster_operation_groups",
        "cluster_ephemeral_runs",
        "cluster_ephemeral_run_secrets",
        "cluster_service_relay_metrics",
        "cluster_remote_events",
        "cluster_remote_event_cursors",
        "cluster_secret_policy",
        "cluster_service_endpoints",
        "cluster_adopted_projects",
        "cluster_adopted_replicas",
        "cluster_received_project_status",
        "cluster_membership",
        "cluster_control_certificate_rotations",
        "cluster_control_leaf_credentials",
        "cluster_worker_certificate_rotation",
        "cluster_worker_credential_owners",
        "cluster_worker_reset",
        "cluster_accepted_assignments",
        "cluster_assignment_recovery_inputs",
        "cluster_assignment_restart_permissions",
        "cluster_delegated_image_trust",
        "cluster_dependency_sequences",
        "cluster_dependency_facts",
        "cluster_disruption_permits",
        "cluster_worker_disruption_receipts",
        "cluster_volume_bindings",
        "cluster_secret_bindings"
    ]

    private static let indexStatements = [
        "cluster_nodes_control_idx": "ON cluster_nodes(role) WHERE role = 'control'",
        "cluster_assignments_node_generation_idx":
            "ON cluster_assignments(node_uuid, project_uuid, generation DESC)",
        "cluster_join_tokens_expiry_idx": "ON cluster_join_tokens(expires_at_ms, token_id)",
        "cluster_remote_events_position_idx": "ON cluster_remote_events(node_uuid, received_sequence DESC)",
        "cluster_ephemeral_runs_pending_idx":
            "ON cluster_ephemeral_runs(operation_uuid) WHERE confirmed_at_ms IS NOT NULL AND finished_at_ms IS NULL",
        "cluster_service_endpoints_node_idx": "ON cluster_service_endpoints(node_uuid, project_uuid)",
        "ownership_cluster_placement_idx":
            "ON ownership_records(node_uuid, placement_id, placement_epoch) WHERE placement_id IS NOT NULL"
    ]
    static let indexes = (Array(indexStatements.keys) + ["cluster_secret_policy_scope_idx", "cluster_worker_disruption_open_scope_idx"]).sorted()

    static let triggers = [
        "cluster_identity_control_only", "cluster_membership_worker_only", "ownership_cluster_placement_immutable"
    ]

    static let migration = SchemaMigration(
        version: version,
        description: "Durable cluster authority, worker membership and placement ownership",
        implementationRevision: "cluster-authority-v1",
        statements: [
            """
            CREATE TABLE cluster_identity (
                singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
                cluster_uuid TEXT NOT NULL CHECK (\(uuid("cluster_uuid"))),
                control_node_uuid TEXT NOT NULL CHECK (\(uuid("control_node_uuid"))),
                membership_epoch INTEGER NOT NULL CHECK (membership_epoch >= 1),
                ca_certificate_der_base64 TEXT
                    CHECK (length(ca_certificate_der_base64) BETWEEN 4 AND 131072),
                ca_certificate_sha256 TEXT CHECK (\(sha256("ca_certificate_sha256"))),
                certificate_generation INTEGER CHECK (certificate_generation > 0),
                recovery_hold INTEGER NOT NULL DEFAULT 0 CHECK (recovery_hold IN (0, 1)),
                recovery_uuid TEXT CHECK (\(uuid("recovery_uuid"))),
                auto_replacement INTEGER NOT NULL DEFAULT 0 CHECK (auto_replacement IN (0, 1)),
                heartbeat_not_ready_ms INTEGER NOT NULL DEFAULT 30000
                    CHECK (heartbeat_not_ready_ms >= 5000),
                heartbeat_unknown_ms INTEGER NOT NULL DEFAULT 120000
                    CHECK (heartbeat_unknown_ms <= 86400000 AND heartbeat_unknown_ms > heartbeat_not_ready_ms),
                CHECK (
                    (ca_certificate_der_base64 IS NULL AND ca_certificate_sha256 IS NULL
                        AND certificate_generation IS NULL)
                    OR (ca_certificate_der_base64 IS NOT NULL AND ca_certificate_sha256 IS NOT NULL
                        AND certificate_generation IS NOT NULL)
                )
            ) STRICT
            """,
            """
            CREATE TABLE cluster_nodes (
                node_uuid TEXT PRIMARY KEY NOT NULL CHECK (\(uuid("node_uuid"))),
                name TEXT NOT NULL UNIQUE CHECK (
                    length(name) BETWEEN 1 AND 253 AND name GLOB '[A-Za-z0-9]*'
                    AND name NOT GLOB '*[^A-Za-z0-9._-]*'
                ),
                role TEXT NOT NULL DEFAULT 'worker' CHECK (role IN ('control', 'worker')),
                address TEXT CHECK (length(address) BETWEEN 1 AND 512),
                labels_json TEXT NOT NULL DEFAULT '{}' CHECK (\(json("labels_json", type: "object"))),
                taints_json TEXT NOT NULL DEFAULT '[]' CHECK (\(json("taints_json", type: "array"))),
                cordoned INTEGER NOT NULL DEFAULT 0 CHECK (cordoned IN (0, 1)),
                condition TEXT NOT NULL CHECK (length(condition) BETWEEN 1 AND 64),
                versions_json TEXT NOT NULL CHECK (\(json("versions_json", type: "object"))),
                capacity_sha256 TEXT CHECK (\(sha256("capacity_sha256"))),
                capacity_report_json TEXT CHECK (length(capacity_report_json) <= 65536
                    AND \(json("capacity_report_json", type: "object"))),
                capacity_received_at_ms INTEGER CHECK (capacity_received_at_ms >= 0),
                last_heartbeat_at_ms INTEGER CHECK (last_heartbeat_at_ms >= 0),
                certificate_generation INTEGER NOT NULL CHECK (certificate_generation > 0),
                leaf_expires_at_ms INTEGER CHECK (leaf_expires_at_ms >= 0),
                server_certificate_sha256 TEXT CHECK (\(sha256("server_certificate_sha256"))),
                client_certificate_sha256 TEXT CHECK (\(sha256("client_certificate_sha256"))),
                revoked_at_ms INTEGER CHECK (revoked_at_ms >= 0),
                requires_reauthorization INTEGER NOT NULL DEFAULT 0 CHECK (requires_reauthorization IN (0, 1)),
                CHECK (role = 'worker' OR requires_reauthorization = 0),
                CHECK (role = 'control' OR address IS NOT NULL),
                CHECK ((capacity_report_json IS NULL) = (capacity_received_at_ms IS NULL)),
                CHECK (capacity_report_json IS NULL OR capacity_sha256 IS NOT NULL),
                CHECK ((leaf_expires_at_ms IS NULL) = (server_certificate_sha256 IS NULL)
                    AND (leaf_expires_at_ms IS NULL) = (client_certificate_sha256 IS NULL))
            ) STRICT
            """,
            """
            CREATE TABLE cluster_volume_bindings (
                project_uuid TEXT NOT NULL CHECK (\(uuid("project_uuid"))),
                volume_name TEXT NOT NULL CHECK (length(volume_name) BETWEEN 1 AND 253),
                node_uuid TEXT NOT NULL REFERENCES cluster_nodes(node_uuid),
                PRIMARY KEY (project_uuid, volume_name)
            ) STRICT
            """,
            """
            CREATE TABLE cluster_join_tokens (
                token_id TEXT PRIMARY KEY NOT NULL CHECK (\(uuid("token_id"))),
                token_sha256 TEXT NOT NULL UNIQUE CHECK (\(sha256("token_sha256"))),
                node_name TEXT NOT NULL CHECK (length(node_name) BETWEEN 1 AND 253),
                node_address TEXT NOT NULL CHECK (length(node_address) BETWEEN 1 AND 512),
                bound_node_uuid TEXT NOT NULL CHECK (\(uuid("bound_node_uuid"))),
                authority_sha256 TEXT NOT NULL CHECK (\(sha256("authority_sha256"))),
                authority_generation INTEGER NOT NULL CHECK (authority_generation > 0),
                issued_at_ms INTEGER NOT NULL CHECK (issued_at_ms >= 0),
                expires_at_ms INTEGER NOT NULL CHECK (expires_at_ms - issued_at_ms = 900000),
                rejoin INTEGER NOT NULL DEFAULT 0 CHECK (rejoin IN (0, 1)),
                used_at_ms INTEGER CHECK (used_at_ms >= issued_at_ms AND used_at_ms < expires_at_ms)
            ) STRICT
            """,
            """
            CREATE TABLE cluster_enrollment_public_receipts (
                token_id TEXT PRIMARY KEY NOT NULL REFERENCES cluster_join_tokens(token_id) ON DELETE CASCADE,
                membership_epoch INTEGER NOT NULL CHECK (membership_epoch > 0),
                authority_der_base64 TEXT NOT NULL CHECK (length(authority_der_base64) BETWEEN 1 AND 87384),
                server_der_base64 TEXT NOT NULL CHECK (length(server_der_base64) BETWEEN 1 AND 87384),
                client_der_base64 TEXT NOT NULL CHECK (length(client_der_base64) BETWEEN 1 AND 87384)
            ) STRICT
            """,
            """
            CREATE TABLE cluster_assignments (
                assignment_uuid TEXT PRIMARY KEY NOT NULL CHECK (\(uuid("assignment_uuid"))),
                cluster_operation_uuid TEXT NOT NULL REFERENCES cluster_operation_groups(cluster_operation_uuid),
                project_uuid TEXT NOT NULL CHECK (\(uuid("project_uuid"))),
                node_uuid TEXT NOT NULL REFERENCES cluster_nodes(node_uuid),
                generation INTEGER NOT NULL CHECK (generation > 0),
                fencing_token TEXT NOT NULL UNIQUE CHECK (\(uuid("fencing_token"))),
                slice_sha256 TEXT NOT NULL CHECK (\(sha256("slice_sha256"))),
                manifest_sha256 TEXT NOT NULL CHECK (\(sha256("manifest_sha256"))),
                node_plan_sha256 TEXT NOT NULL CHECK (\(sha256("node_plan_sha256"))),
                state TEXT NOT NULL CHECK (state IN ('pending', 'executed', 'refused', 'failed', 'unreachable', 'held')),
                UNIQUE (cluster_operation_uuid, node_uuid),
                UNIQUE (project_uuid, node_uuid, generation)
            ) STRICT
            """,
            """
            CREATE TABLE cluster_operation_groups (
                cluster_operation_uuid TEXT PRIMARY KEY NOT NULL CHECK (\(uuid("cluster_operation_uuid"))),
                project_uuid TEXT NOT NULL CHECK (\(uuid("project_uuid"))),
                cluster_plan_sha256 TEXT NOT NULL CHECK (\(sha256("cluster_plan_sha256"))),
                direction TEXT NOT NULL CHECK (direction IN ('start', 'teardown')),
                lifecycle_command TEXT CHECK (lifecycle_command IN ('up', 'down', 'start', 'stop', 'restart', 'rm', 'run', 'update')),
                execution_options_json TEXT CHECK (execution_options_json IS NULL OR \(json("execution_options_json", type: "object", maximumLength: 16_384))),
                canonical_manifest TEXT NOT NULL CHECK (length(canonical_manifest) BETWEEN 1 AND 1048576),
                placement_map_json TEXT NOT NULL CHECK (length(placement_map_json) BETWEEN 1 AND 2097152
                    AND \(json("placement_map_json", type: "object", maximumLength: 2_097_152))),
                node_outcomes_json TEXT NOT NULL CHECK (\(json("node_outcomes_json", type: "object")))
            ) STRICT
            """,
            """
            CREATE TABLE cluster_recovery_generation_floors (
                node_uuid TEXT NOT NULL REFERENCES cluster_nodes(node_uuid),
                project_uuid TEXT NOT NULL CHECK (\(uuid("project_uuid"))),
                generation INTEGER NOT NULL CHECK (generation > 0),
                fencing_token TEXT NOT NULL CHECK (\(uuid("fencing_token"))),
                PRIMARY KEY (node_uuid, project_uuid)
            ) STRICT
            """,
            """
            CREATE TABLE cluster_recovery_worker_receipts (
                node_uuid TEXT PRIMARY KEY NOT NULL REFERENCES cluster_nodes(node_uuid),
                recovery_uuid TEXT NOT NULL CHECK (\(uuid("recovery_uuid"))),
                node_membership_epoch INTEGER NOT NULL CHECK (node_membership_epoch > 0),
                next_project_uuid TEXT CHECK (\(uuid("next_project_uuid"))),
                last_page_sha256 TEXT NOT NULL CHECK (\(sha256("last_page_sha256")))
            ) STRICT
            """,
            """
            CREATE TABLE cluster_remote_events (
                received_sequence INTEGER PRIMARY KEY,
                node_uuid TEXT NOT NULL REFERENCES cluster_nodes(node_uuid),
                event_id TEXT NOT NULL CHECK (length(event_id) BETWEEN 1 AND 255),
                event_sha256 TEXT NOT NULL CHECK (\(sha256("event_sha256"))),
                cursor TEXT NOT NULL CHECK (length(cursor) BETWEEN 1 AND 2048),
                payload_json_redacted TEXT NOT NULL CHECK (\(json("payload_json_redacted", type: "object"))),
                UNIQUE (node_uuid, event_id)
            ) STRICT
            """,
            """
            CREATE TABLE cluster_remote_event_cursors (
                node_uuid TEXT PRIMARY KEY NOT NULL REFERENCES cluster_nodes(node_uuid),
                cursor TEXT CHECK (length(cursor) BETWEEN 1 AND 1024),
                last_page_sha256 TEXT NOT NULL CHECK (\(sha256("last_page_sha256")))
            ) STRICT
            """,
            """
            CREATE TABLE cluster_secret_policy (
                node_uuid TEXT NOT NULL REFERENCES cluster_nodes(node_uuid),
                project_uuid TEXT CHECK (\(uuid("project_uuid"))),
                authorized_epoch INTEGER NOT NULL CHECK (authorized_epoch > 0),
                allowed INTEGER NOT NULL CHECK (allowed IN (0, 1))
            ) STRICT
            """,
            """
            CREATE UNIQUE INDEX cluster_secret_policy_scope_idx
            ON cluster_secret_policy(node_uuid, COALESCE(project_uuid, ''))
            """,
            """
            CREATE TABLE cluster_adopted_projects (
                project_uuid TEXT PRIMARY KEY NOT NULL CHECK (\(uuid("project_uuid"))),
                project_id TEXT NOT NULL UNIQUE REFERENCES projects(id) ON DELETE CASCADE,
                project_name TEXT NOT NULL CHECK (length(project_name) BETWEEN 1 AND 128),
                control_node_uuid TEXT NOT NULL REFERENCES cluster_nodes(node_uuid)
            ) STRICT
            """,
            """
            CREATE TABLE cluster_adopted_replicas (
                project_uuid TEXT NOT NULL REFERENCES cluster_adopted_projects(project_uuid) ON DELETE CASCADE,
                service_name TEXT NOT NULL CHECK (length(service_name) BETWEEN 1 AND 128),
                replica_index INTEGER NOT NULL CHECK (replica_index >= 0),
                placement_id TEXT NOT NULL UNIQUE CHECK (\(uuid("placement_id"))),
                PRIMARY KEY (project_uuid, service_name, replica_index)
            ) STRICT
            """,
            """
            CREATE TABLE cluster_service_endpoints (
                project_uuid TEXT NOT NULL CHECK (\(uuid("project_uuid"))),
                assignment_uuid TEXT NOT NULL REFERENCES cluster_assignments(assignment_uuid),
                service_name TEXT NOT NULL CHECK (length(service_name) BETWEEN 1 AND 253),
                node_uuid TEXT NOT NULL REFERENCES cluster_nodes(node_uuid),
                replica_index INTEGER NOT NULL CHECK (replica_index >= 0),
                placement_id TEXT NOT NULL CHECK (\(uuid("placement_id"))),
                placement_epoch INTEGER NOT NULL CHECK (placement_epoch > 0),
                port INTEGER NOT NULL CHECK (port BETWEEN 1 AND 65535),
                PRIMARY KEY (project_uuid, service_name, node_uuid, replica_index, port)
            ) STRICT
            """,
            """
            CREATE TABLE cluster_received_project_status (
                project_uuid TEXT NOT NULL CHECK (\(uuid("project_uuid"))),
                node_uuid TEXT NOT NULL REFERENCES cluster_nodes(node_uuid),
                assignment_uuid TEXT NOT NULL REFERENCES cluster_assignments(assignment_uuid),
                observed_at_ms INTEGER NOT NULL CHECK (observed_at_ms >= 0),
                received_at_ms INTEGER NOT NULL CHECK (received_at_ms >= 0),
                observation_json TEXT NOT NULL CHECK (\(json("observation_json", type: "object"))),
                PRIMARY KEY (project_uuid, node_uuid)
            ) STRICT
            """,
            """
            CREATE TABLE cluster_membership (
                singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
                cluster_uuid TEXT NOT NULL CHECK (\(uuid("cluster_uuid"))),
                node_uuid TEXT NOT NULL CHECK (\(uuid("node_uuid"))),
                control_node_uuid TEXT NOT NULL
                    CHECK (\(uuid("control_node_uuid")) AND control_node_uuid <> node_uuid),
                ca_certificate_sha256 TEXT NOT NULL CHECK (\(sha256("ca_certificate_sha256"))),
                certificate_generation INTEGER NOT NULL CHECK (certificate_generation > 0),
                membership_epoch INTEGER NOT NULL CHECK (membership_epoch > 0),
                credential_owner_uuid TEXT CHECK (\(uuid("credential_owner_uuid"))),
                server_certificate_sha256 TEXT CHECK (\(sha256("server_certificate_sha256"))),
                client_certificate_sha256 TEXT CHECK (\(sha256("client_certificate_sha256"))),
                leaf_expires_at_ms INTEGER CHECK (leaf_expires_at_ms >= 0),
                ca_der_base64 TEXT CHECK (length(ca_der_base64) BETWEEN 4 AND 87384),
                CHECK ((credential_owner_uuid IS NULL) = (server_certificate_sha256 IS NULL)
                    AND (credential_owner_uuid IS NULL) = (client_certificate_sha256 IS NULL))
            ) STRICT
            """,
            """
            CREATE TABLE cluster_control_certificate_rotations (
                node_uuid TEXT PRIMARY KEY NOT NULL REFERENCES cluster_nodes(node_uuid),
                rotation_uuid TEXT NOT NULL UNIQUE CHECK (\(uuid("rotation_uuid"))),
                authority_generation INTEGER NOT NULL CHECK (authority_generation > 0),
                requests_sha256 TEXT NOT NULL CHECK (\(sha256("requests_sha256"))),
                previous_server_sha256 TEXT NOT NULL CHECK (\(sha256("previous_server_sha256"))),
                previous_client_sha256 TEXT NOT NULL CHECK (\(sha256("previous_client_sha256"))),
                server_sha256 TEXT NOT NULL CHECK (\(sha256("server_sha256"))),
                client_sha256 TEXT NOT NULL CHECK (\(sha256("client_sha256"))),
                expires_at_ms INTEGER NOT NULL CHECK (expires_at_ms >= 0),
                certificates_json TEXT NOT NULL CHECK (\(json("certificates_json", type: "object", maximumLength: 262_200))),
                committed INTEGER NOT NULL DEFAULT 0 CHECK (committed IN (0, 1))
            ) STRICT
            """,
            """
            CREATE TABLE cluster_control_leaf_credentials (
                state TEXT PRIMARY KEY NOT NULL CHECK (state IN ('active', 'pending')),
                owner_uuid TEXT NOT NULL UNIQUE CHECK (\(uuid("owner_uuid"))),
                authority_generation INTEGER NOT NULL CHECK (authority_generation > 0),
                authority_sha256 TEXT NOT NULL CHECK (\(sha256("authority_sha256"))),
                certificates_json TEXT CHECK (\(json("certificates_json", type: "object", maximumLength: 262_200))),
                expires_at_ms INTEGER CHECK (expires_at_ms >= 0),
                CHECK ((certificates_json IS NULL) = (expires_at_ms IS NULL)),
                CHECK (state = 'pending' OR certificates_json IS NOT NULL)
            ) STRICT
            """,
            """
            CREATE TABLE cluster_worker_certificate_rotation (
                singleton INTEGER PRIMARY KEY CHECK (singleton = 1) REFERENCES cluster_membership(singleton) ON DELETE CASCADE,
                rotation_uuid TEXT NOT NULL CHECK (\(uuid("rotation_uuid"))),
                previous_owner_uuid TEXT NOT NULL CHECK (\(uuid("previous_owner_uuid"))),
                requests_json TEXT CHECK (\(json("requests_json", type: "object", maximumLength: 8192))),
                certificates_json TEXT CHECK (\(json("certificates_json", type: "object", maximumLength: 262_200)))
            ) STRICT
            """,
            """
            CREATE TABLE cluster_worker_credential_owners (
                owner_uuid TEXT PRIMARY KEY NOT NULL CHECK (\(uuid("owner_uuid"))),
                cluster_uuid TEXT NOT NULL CHECK (\(uuid("cluster_uuid"))),
                node_uuid TEXT NOT NULL CHECK (\(uuid("node_uuid"))),
                authority_generation INTEGER NOT NULL CHECK (authority_generation > 0)
            ) STRICT
            """,
            """
            CREATE TABLE cluster_worker_reset (
                singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
                reset_uuid TEXT NOT NULL CHECK (\(uuid("reset_uuid"))),
                cluster_uuid TEXT NOT NULL CHECK (\(uuid("cluster_uuid"))),
                node_uuid TEXT NOT NULL CHECK (\(uuid("node_uuid"))),
                plan_sha256 TEXT NOT NULL CHECK (\(sha256("plan_sha256"))),
                completed INTEGER NOT NULL DEFAULT 0 CHECK (completed IN (0, 1))
            ) STRICT
            """,
            """
            CREATE TABLE cluster_accepted_assignments (
                assignment_uuid TEXT PRIMARY KEY NOT NULL CHECK (\(uuid("assignment_uuid"))),
                project_uuid TEXT NOT NULL CHECK (\(uuid("project_uuid"))),
                generation INTEGER NOT NULL CHECK (generation > 0),
                fencing_token TEXT NOT NULL CHECK (\(uuid("fencing_token"))),
                manifest_sha256 TEXT NOT NULL CHECK (\(sha256("manifest_sha256"))),
                placement_map_sha256 TEXT NOT NULL CHECK (\(sha256("placement_map_sha256"))),
                node_plan_sha256 TEXT NOT NULL CHECK (\(sha256("node_plan_sha256"))),
                UNIQUE (project_uuid, generation)
            ) STRICT
            """,
            """
            CREATE TABLE cluster_assignment_restart_permissions (
                assignment_uuid TEXT NOT NULL REFERENCES cluster_accepted_assignments(assignment_uuid) ON DELETE CASCADE,
                resource_uuid TEXT NOT NULL CHECK (\(uuid("resource_uuid"))),
                PRIMARY KEY (assignment_uuid, resource_uuid)
            ) STRICT
            """,
            """
            CREATE TABLE cluster_assignment_recovery_inputs (
                assignment_uuid TEXT PRIMARY KEY NOT NULL REFERENCES cluster_accepted_assignments(assignment_uuid),
                cluster_uuid TEXT NOT NULL CHECK (\(uuid("cluster_uuid"))),
                node_uuid TEXT NOT NULL CHECK (\(uuid("node_uuid"))),
                control_node_uuid TEXT NOT NULL CHECK (\(uuid("control_node_uuid"))),
                authority_sha256 TEXT NOT NULL CHECK (\(sha256("authority_sha256"))),
                accepted_release TEXT NOT NULL CHECK (length(accepted_release) BETWEEN 1 AND 128),
                cluster_operation_uuid TEXT NOT NULL CHECK (\(uuid("cluster_operation_uuid"))),
                canonical_manifest TEXT NOT NULL CHECK (length(canonical_manifest) BETWEEN 1 AND 1048576),
                placement_map_json TEXT NOT NULL CHECK (length(placement_map_json) BETWEEN 1 AND 2097152
                    AND \(json("placement_map_json", type: "object", maximumLength: 2_097_152))),
                observed_at_ms INTEGER CHECK (observed_at_ms >= 0),
                observation_json TEXT CHECK (length(observation_json) <= 1048576 AND \(json("observation_json", type: "array"))),
                superseded_stop_plan_json TEXT CHECK (\(json("superseded_stop_plan_json", type: "object", maximumLength: 8_388_608))),
                CHECK ((observed_at_ms IS NULL) = (observation_json IS NULL))
            ) STRICT
            """,
            """
            CREATE TABLE cluster_delegated_image_trust (
                assignment_uuid TEXT NOT NULL REFERENCES cluster_accepted_assignments(assignment_uuid),
                service_name TEXT NOT NULL CHECK (length(service_name) BETWEEN 1 AND 63),
                descriptor_digest TEXT NOT NULL CHECK (length(descriptor_digest) = 71
                    AND substr(descriptor_digest, 1, 7) = 'sha256:' AND \(sha256("substr(descriptor_digest, 8)"))),
                record_json TEXT NOT NULL CHECK (length(record_json) <= 16384 AND \(json("record_json", type: "object"))),
                PRIMARY KEY (assignment_uuid, service_name, descriptor_digest)
            ) STRICT
            """,
            """
            CREATE TABLE cluster_dependency_sequences (
                project_uuid TEXT NOT NULL CHECK (\(uuid("project_uuid"))),
                placement_id TEXT NOT NULL CHECK (\(uuid("placement_id"))),
                last_sequence INTEGER NOT NULL CHECK (last_sequence > 0),
                PRIMARY KEY (project_uuid, placement_id)
            ) STRICT
            """,
            """
            CREATE TABLE cluster_dependency_facts (
                cluster_operation_uuid TEXT NOT NULL CHECK (\(uuid("cluster_operation_uuid"))),
                project_uuid TEXT NOT NULL CHECK (\(uuid("project_uuid"))),
                node_uuid TEXT NOT NULL CHECK (\(uuid("node_uuid"))),
                placement_id TEXT NOT NULL CHECK (\(uuid("placement_id"))),
                placement_epoch INTEGER NOT NULL CHECK (placement_epoch > 0),
                assignment_generation INTEGER NOT NULL CHECK (assignment_generation > 0),
                observation_sequence INTEGER NOT NULL CHECK (observation_sequence > 0),
                state TEXT NOT NULL CHECK (state IN ('unavailable', 'started', 'ready', 'completed', 'stopped', 'removed')),
                restart_verified INTEGER NOT NULL DEFAULT 0 CHECK (restart_verified IN (0, 1)),
                resource_uuid TEXT CHECK (resource_uuid IS NULL OR \(uuid("resource_uuid"))),
                observed_at_ms INTEGER NOT NULL CHECK (observed_at_ms >= 0),
                received_at_ms INTEGER NOT NULL CHECK (received_at_ms >= 0),
                PRIMARY KEY (cluster_operation_uuid, project_uuid, node_uuid, placement_id, placement_epoch, assignment_generation)
            ) STRICT
            """,
            """
            CREATE TABLE cluster_disruption_permits (
                permit_uuid TEXT PRIMARY KEY NOT NULL CHECK (\(uuid("permit_uuid"))),
                cluster_operation_uuid TEXT NOT NULL REFERENCES cluster_operation_groups(cluster_operation_uuid),
                placement_id TEXT NOT NULL CHECK (\(uuid("placement_id"))),
                mode TEXT NOT NULL CHECK (mode IN ('rollout', 'drain')),
                reserved_at_ms INTEGER NOT NULL CHECK (reserved_at_ms >= 0),
                dispatched_at_ms INTEGER CHECK (dispatched_at_ms >= reserved_at_ms),
                completed_at_ms INTEGER CHECK (completed_at_ms >= dispatched_at_ms AND dispatched_at_ms IS NOT NULL),
                previous_observation_sequence INTEGER CHECK (previous_observation_sequence > 0),
                previous_resource_uuid TEXT CHECK (previous_resource_uuid IS NULL OR \(uuid("previous_resource_uuid"))),
                promoted_resource_uuid TEXT CHECK (promoted_resource_uuid IS NULL OR
                    (\(uuid("promoted_resource_uuid")) AND dispatched_at_ms IS NOT NULL AND mode = 'rollout'
                     AND promoted_resource_uuid != previous_resource_uuid)),
                UNIQUE (cluster_operation_uuid, placement_id),
                CHECK ((dispatched_at_ms IS NULL AND previous_observation_sequence IS NULL AND previous_resource_uuid IS NULL)
                    OR (dispatched_at_ms IS NOT NULL AND previous_observation_sequence IS NOT NULL AND previous_resource_uuid IS NOT NULL))
            ) STRICT
            """,
            """
            CREATE TABLE cluster_ephemeral_runs (
                operation_uuid TEXT PRIMARY KEY NOT NULL CHECK (\(uuid("operation_uuid"))),
                project_uuid TEXT NOT NULL CHECK (\(uuid("project_uuid"))),
                node_uuid TEXT NOT NULL CHECK (\(uuid("node_uuid"))),
                service_name TEXT NOT NULL CHECK (length(service_name) BETWEEN 1 AND 63),
                scope_sha256 TEXT NOT NULL CHECK (\(sha256("scope_sha256"))),
                manifest_sha256 TEXT NOT NULL CHECK (\(sha256("manifest_sha256"))),
                node_plan_sha256 TEXT NOT NULL CHECK (\(sha256("node_plan_sha256"))),
                execution_options_sha256 TEXT NOT NULL CHECK (\(sha256("execution_options_sha256"))),
                image_descriptor_digest TEXT NOT NULL CHECK (substr(image_descriptor_digest, 1, 7) = 'sha256:'
                    AND \(sha256("substr(image_descriptor_digest, 8)"))),
                confirmation_sha256 TEXT NOT NULL UNIQUE CHECK (\(sha256("confirmation_sha256"))),
                authority_sha256 TEXT NOT NULL CHECK (\(sha256("authority_sha256"))),
                certificate_generation INTEGER NOT NULL CHECK (certificate_generation > 0),
                subject_id TEXT NOT NULL CHECK (length(subject_id) BETWEEN 1 AND 128),
                planned_at_ms INTEGER NOT NULL CHECK (planned_at_ms >= 0),
                confirmed_at_ms INTEGER CHECK (confirmed_at_ms >= planned_at_ms),
                finished_at_ms INTEGER CHECK (finished_at_ms IS NULL OR (confirmed_at_ms IS NOT NULL AND finished_at_ms >= confirmed_at_ms)),
                terminal_status TEXT CHECK (terminal_status IN ('executed', 'failed')),
                CHECK ((finished_at_ms IS NULL) = (terminal_status IS NULL))
            ) STRICT
            """,
            """
            CREATE TABLE cluster_ephemeral_run_secrets (
                operation_uuid TEXT NOT NULL REFERENCES cluster_ephemeral_runs(operation_uuid),
                workload_uuid TEXT NOT NULL CHECK (\(uuid("workload_uuid"))),
                name TEXT NOT NULL CHECK (length(name) BETWEEN 1 AND 128),
                phase TEXT NOT NULL CHECK (phase IN ('reserved', 'installed', 'revoking', 'revoked')),
                PRIMARY KEY (operation_uuid, name)
            ) STRICT
            """,
            """
            CREATE TABLE cluster_service_relay_metrics (
                singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
                node_uuid TEXT NOT NULL REFERENCES cluster_nodes(node_uuid),
                sampler_uuid TEXT NOT NULL CHECK (\(uuid("sampler_uuid"))),
                total_bytes INTEGER NOT NULL CHECK (total_bytes >= 0),
                sampler_bytes INTEGER NOT NULL CHECK (sampler_bytes >= 0 AND sampler_bytes <= total_bytes),
                open_streams INTEGER NOT NULL CHECK (open_streams BETWEEN 0 AND stream_limit),
                stream_limit INTEGER NOT NULL CHECK (stream_limit BETWEEN 1 AND 512),
                per_node_limit INTEGER NOT NULL CHECK (per_node_limit BETWEEN 1 AND stream_limit),
                sampled_at_ms INTEGER NOT NULL CHECK (sampled_at_ms >= 0)
            ) STRICT
            """,
            """
            CREATE TABLE cluster_worker_disruption_receipts (
                permit_uuid TEXT PRIMARY KEY NOT NULL CHECK (\(uuid("permit_uuid"))),
                assignment_uuid TEXT NOT NULL REFERENCES cluster_accepted_assignments(assignment_uuid) ON DELETE CASCADE,
                placement_id TEXT NOT NULL CHECK (\(uuid("placement_id"))),
                mode TEXT NOT NULL CHECK (mode IN ('rollout', 'drain')),
                dispatch_sha256 TEXT NOT NULL CHECK (\(sha256("dispatch_sha256"))),
                previous_resource_uuid TEXT NOT NULL CHECK (\(uuid("previous_resource_uuid"))),
                opened_at_ms INTEGER CHECK (opened_at_ms >= 0),
                expired_unopened_at_ms INTEGER CHECK (expired_unopened_at_ms >= 0),
                effect_sequence INTEGER CHECK (effect_sequence > 0),
                effect_resource_uuid TEXT CHECK (effect_resource_uuid IS NULL OR \(uuid("effect_resource_uuid"))),
                finished_at_ms INTEGER CHECK (finished_at_ms >= opened_at_ms),
                CHECK ((opened_at_ms IS NULL) != (expired_unopened_at_ms IS NULL)),
                CHECK ((effect_sequence IS NULL AND effect_resource_uuid IS NULL AND finished_at_ms IS NULL) OR
                    (effect_sequence IS NOT NULL AND effect_resource_uuid IS NOT NULL AND finished_at_ms IS NOT NULL
                     AND opened_at_ms IS NOT NULL))
            ) STRICT
            """,
            """
            CREATE UNIQUE INDEX cluster_worker_disruption_open_scope_idx
            ON cluster_worker_disruption_receipts(assignment_uuid, placement_id, mode) WHERE opened_at_ms IS NOT NULL
            """,
            """
            CREATE TABLE cluster_secret_bindings (
                assignment_uuid TEXT NOT NULL REFERENCES cluster_accepted_assignments(assignment_uuid),
                workload_uuid TEXT NOT NULL CHECK (\(uuid("workload_uuid"))),
                name TEXT NOT NULL CHECK (length(name) BETWEEN 1 AND 128),
                service_name TEXT NOT NULL CHECK (length(service_name) BETWEEN 1 AND 63),
                binding_uuid TEXT NOT NULL UNIQUE CHECK (\(uuid("binding_uuid"))),
                generation INTEGER NOT NULL CHECK (generation > 0),
                phase TEXT NOT NULL CHECK (phase IN ('reserved', 'installed', 'revoking', 'revoked')),
                PRIMARY KEY (assignment_uuid, workload_uuid, generation, name)
            ) STRICT
            """,
            """
            CREATE TRIGGER cluster_identity_control_only BEFORE INSERT ON cluster_identity
            WHEN EXISTS (SELECT 1 FROM cluster_membership)
            BEGIN
                SELECT RAISE(ABORT, 'Worker membership already exists');
            END
            """,
            """
            CREATE TRIGGER cluster_membership_worker_only BEFORE INSERT ON cluster_membership
            WHEN EXISTS (SELECT 1 FROM cluster_identity)
            BEGIN
                SELECT RAISE(ABORT, 'Control identity already exists');
            END
            """,
            "ALTER TABLE ownership_records ADD COLUMN node_uuid TEXT CHECK (\(uuid("node_uuid")))",
            "ALTER TABLE image_digest_locks ADD COLUMN node_uuid TEXT CHECK (\(uuid("node_uuid")))",
            "ALTER TABLE ownership_records ADD COLUMN placement_id TEXT CHECK (\(uuid("placement_id")))",
            """
            ALTER TABLE ownership_records ADD COLUMN placement_epoch INTEGER
            CHECK (
                (node_uuid IS NULL AND placement_id IS NULL AND placement_epoch IS NULL)
                OR (
                    node_uuid IS NOT NULL AND placement_id IS NOT NULL
                    AND placement_epoch IS NOT NULL AND placement_epoch > 0
                    AND typeof(placement_epoch) = 'integer'
                )
            )
            """,
            """
            CREATE TRIGGER ownership_cluster_placement_immutable
            BEFORE UPDATE OF node_uuid, placement_id, placement_epoch ON ownership_records
            WHEN OLD.placement_id IS NOT NULL
                AND (OLD.node_uuid IS NOT NEW.node_uuid
                    OR OLD.placement_id IS NOT NEW.placement_id
                    OR OLD.placement_epoch IS NOT NEW.placement_epoch)
            BEGIN
                SELECT RAISE(ABORT, 'Cluster ownership placement is immutable');
            END
            """
        ] + indexStatements.sorted { $0.key < $1.key }.map {
            let uniqueness = $0.key == "cluster_nodes_control_idx" ? "UNIQUE " : ""
            return "CREATE \(uniqueness)INDEX \($0.key) \($0.value)"
        }
    )

    static func uuid(_ column: String) -> String {
        """
        length(\(column)) = 36 AND \(column) NOT GLOB '*[^0-9a-f-]*'
        AND substr(\(column), 9, 1) = '-' AND substr(\(column), 14, 1) = '-'
        AND substr(\(column), 19, 1) = '-' AND substr(\(column), 24, 1) = '-'
        AND length(replace(\(column), '-', '')) = 32
        """
    }

    static func sha256(_ column: String) -> String {
        "length(\(column)) = 64 AND \(column) NOT GLOB '*[^0-9a-f]*'"
    }

    private static func json(_ column: String, type: String, maximumLength: Int = 1_048_576) -> String {
        "length(\(column)) <= \(maximumLength) AND json_valid(\(column)) AND json_type(\(column)) = '\(type)'"
    }
}
