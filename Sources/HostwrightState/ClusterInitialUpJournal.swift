import Foundation
import HostwrightControlPlane
import HostwrightCore
import HostwrightObservability

package struct ClusterInitialUpJournal: Sendable {
    package struct Options: Codable, Equatable, Sendable {
        let initialUpVersion: Int
        package let clusterUUID: UUID
        package let controlNodeUUID: UUID
        package let membershipEpoch: Int64
        package let certificateGeneration: Int64
        package let authoritySHA256: String
        package let subject: String
        package let timeoutSeconds: Int
        package let parallelism: Int
        package let recoveryAuthorization: RecoveryAuthorization?
        package let delegatedImageTrust: [String: ClusterDelegatedImageTrustBundle]?
        package let controlManifestPath: String?

        package init(
            authority: ClusterWorkerRemovalAuthority, subject: String, timeoutSeconds: Int, parallelism: Int,
            recoveryAuthorization: RecoveryAuthorization? = nil, delegatedImageTrust: [String: ClusterDelegatedImageTrustBundle]? = nil,
            controlManifestPath: String? = nil
        ) {
            initialUpVersion = 1
            clusterUUID = authority.clusterUUID
            controlNodeUUID = authority.controlNodeUUID
            membershipEpoch = authority.membershipEpoch
            certificateGeneration = authority.authorityGeneration
            authoritySHA256 = authority.authoritySHA256
            self.subject = subject
            self.timeoutSeconds = timeoutSeconds
            self.parallelism = parallelism
            self.recoveryAuthorization = recoveryAuthorization
            self.delegatedImageTrust = delegatedImageTrust
            self.controlManifestPath = controlManifestPath
        }

        package func matches(_ authority: ClusterWorkerRemovalAuthority) -> Bool {
            membershipEpoch == authority.membershipEpoch && matchesStatusAuthority(authority)
        }

        func matchesStatusAuthority(_ authority: ClusterWorkerRemovalAuthority) -> Bool {
            initialUpVersion == 1 && clusterUUID == authority.clusterUUID && controlNodeUUID == authority.controlNodeUUID
                && membershipEpoch > 0 && membershipEpoch <= authority.membershipEpoch && certificateGeneration == authority.authorityGeneration
                && authoritySHA256 == authority.authoritySHA256
        }
    }

    package struct RecoveryAuthorization: Codable, Equatable, Sendable {
        package let request: ControlRequestEnvelope
        package let identityGeneration: Int

        package init(request: ControlRequestEnvelope, identityGeneration: Int) {
            self.request = request
            self.identityGeneration = identityGeneration
        }
    }

    package struct Outcome: Codable, Equatable, Sendable {
        package enum Status: String, Codable, Sendable { case pending, executed, failed, unreachable, held }

        package let status: Status
        package let result: String?
        package let waitingPlacementID: UUID?

        package init(status: Status, result: String? = nil, waitingPlacementID: UUID? = nil) {
            self.status = status
            self.result = result
            self.waitingPlacementID = waitingPlacementID
        }
    }

    package struct Entry: Equatable, Sendable {
        package let operationUUID: UUID
        package let projectUUID: UUID
        package let planSHA256: String
        package let inputs: ClusterAssignmentRecoveryInputs
        package let options: Options
        package let assignments: [UUID: ClusterAssignmentBinding]
        package let outcomes: [UUID: Outcome]
    }

    package struct PlacementUsage: Equatable, Sendable {
        package let projectUUID: UUID
        package let subject: String
        package let inputs: ClusterAssignmentRecoveryInputs
        package let nodes: Set<UUID>
    }

    let store: SQLiteStateStore

    package init(store: SQLiteStateStore) { self.store = store }

    package func begin(
        operation: UUID, project: UUID, planSHA256: String, inputs: ClusterAssignmentRecoveryInputs,
        options: Options, assignments: [UUID: ClusterAssignmentBinding],
        placementPins: [UUID: ClusterNodeRepository.PlacementPin], authority: ClusterWorkerRemovalAuthority,
        volumeBindings: (localProjectID: String, owners: [String: UUID])? = nil
    ) throws -> Entry {
        let nodes = Set(assignments.keys)
        let control = authority.controlNodeUUID
        guard options.matches(authority), !assignments.isEmpty, Set(placementPins.keys) == nodes,
              (options.controlManifestPath != nil) == nodes.contains(control),
              assignments.values.allSatisfy({ $0.projectUUID == project && $0.generation == 1 }) else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        if nodes.contains(control) {
            guard let path = options.controlManifestPath,
                  try HostwrightLocalPathResolver.normalizedAbsolutePath(path, role: "control manifest") == path else {
                throw ClusterAssignmentStateError.invalidBinding
            }
            let placement = try JSONDecoder().decode(StoredPlacementMap.self, from: Data(inputs.canonicalPlacementMapJSON.utf8))
            guard placement.projectUUID == project, Set(placement.replicas.map(\.nodeUUID)) == nodes else {
                throw ClusterAssignmentStateError.invalidBinding
            }
        }
        if let delegated = options.delegatedImageTrust {
            guard Set(delegated.keys) == Set(nodes.subtracting([control]).map { $0.uuidString.lowercased() }) else {
                throw ClusterAssignmentStateError.invalidBinding
            }
            for bundle in delegated.values { try bundle.validate() }
        }
        let manifestHash = inputs.manifestSHA256
        let placementHash = inputs.placementMapSHA256
        guard assignments.values.allSatisfy({ $0.manifestSHA256 == manifestHash && $0.placementMapSHA256 == placementHash }) else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        let outcomes = assignments.mapValues { _ in Outcome(status: .pending) }
        return try store.withValidatedConnection { connection in
            try connection.transaction {
                try Self.requireAuthority(authority, on: connection)
                try ClusterNodeRepository.requirePlacementPins(placementPins, controlNode: control, on: connection)
                guard try connection.query(
                    "SELECT 1 FROM cluster_operation_groups WHERE project_uuid = ? LIMIT 1", bindings: [Self.key(project)]
                ).isEmpty else { throw ClusterAssignmentStateError.conflictingReplay }
                if let volumeBindings {
                    guard HostwrightResourceUUID.legacy(kind: "project", identifier: volumeBindings.localProjectID) == project.uuidString.lowercased(),
                          Set(volumeBindings.owners.values).isSubset(of: Set(assignments.keys)) else {
                        throw ClusterVolumeTopologyError.invalidBinding
                    }
                    try ClusterVolumeTopologyRepository.bind(
                        volumeBindings.owners, projectUUID: project, localProjectID: volumeBindings.localProjectID, on: connection
                    )
                }
                try connection.run("""
                    INSERT INTO cluster_operation_groups (
                        cluster_operation_uuid, project_uuid, cluster_plan_sha256, direction, lifecycle_command,
                        canonical_manifest, placement_map_json, execution_options_json, node_outcomes_json
                    ) VALUES (?, ?, ?, 'start', 'up', ?, ?, ?, ?)
                    """, bindings: [
                        Self.key(operation), Self.key(project), .text(planSHA256), .text(inputs.canonicalManifest),
                        .text(inputs.canonicalPlacementMapJSON), .text(try Self.encode(options)),
                        .text(try Self.encodeOutcomes(outcomes))
                    ])
                let context = ClusterOperationContext(clusterOperationUUID: operation)
                let decision = try EventLedger.clusterRecord(.placementDecided, operation: context, nodeUUID: authority.controlNodeUUID)
                try EventLedger.insert(decision.redacted(), on: connection)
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
                return Entry(operationUUID: operation, projectUUID: project, planSHA256: planSHA256,
                             inputs: inputs, options: options, assignments: assignments, outcomes: outcomes)
            }
        }
    }

    package func load(project: UUID) throws -> Entry? {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction { try Self.load(project: project, on: connection) }
        }
    }

    package func requireControlAssignment(
        binding: ClusterAssignmentBinding, operation: UUID, authority: ClusterWorkerRemovalAuthority, manifestPath: String? = nil
    ) throws -> ClusterAcceptedAssignment {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try Self.requireControlAssignment(binding, operation: operation, authority: authority, manifestPath: manifestPath, on: connection)
            }
        }
    }

    private static func requireControlAssignment(
        _ binding: ClusterAssignmentBinding, operation: UUID, authority: ClusterWorkerRemovalAuthority,
        manifestPath: String?, on connection: SQLiteConnection
    ) throws -> ClusterAcceptedAssignment {
        try requireAuthority(authority, on: connection)
        let node = authority.controlNodeUUID
        guard let saved = try load(project: binding.projectUUID, on: connection),
              saved.options.matches(authority), saved.operationUUID == operation, saved.assignments[node] == binding,
              let savedPath = saved.options.controlManifestPath, manifestPath.map({ $0 == savedPath }) ?? true,
              try !hasTeardown(project: binding.projectUUID, on: connection),
              try !hasUnsettledDisruptions(project: binding.projectUUID, on: connection) else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        return ClusterAcceptedAssignment(binding: binding, inputs: saved.inputs, nodeUUID: node,
                                         controlNodeUUID: node, clusterOperationUUID: operation)
    }

    package func stageControlUpIntent(
        _ intent: OperationGroupRecord, binding: ClusterAssignmentBinding, operation: UUID,
        authority: ClusterWorkerRemovalAuthority, manifestPath: String
    ) throws {
        try Self.validateControlIntent(intent, command: "up", binding: binding, operation: operation)
        try store.withValidatedConnection { connection in
            try connection.transaction {
                _ = try Self.requireControlAssignment(binding, operation: operation, authority: authority, manifestPath: manifestPath, on: connection)
                try persistControlIntent(intent, binding: binding, on: connection)
            }
        }
    }

    private static func validateControlIntent(
        _ intent: OperationGroupRecord, command: String, binding: ClusterAssignmentBinding, operation: UUID
    ) throws {
        guard intent.groupKind == "lifecycle-v1", intent.plannedActionType == command, intent.operationID == operation.uuidString.lowercased(),
              intent.planHash == binding.nodePlanSHA256, intent.groupIdempotencyKey == binding.nodePlanSHA256,
              intent.fencingToken == binding.fencingToken.uuidString.lowercased(),
              intent.status == .interrupted, intent.checkpoint == "intent-persisted", intent.lockOwner == nil,
              intent.lockExpiresAt == nil else { throw ClusterAssignmentStateError.invalidBinding }
    }

    private func persistControlIntent(
        _ intent: OperationGroupRecord, binding: ClusterAssignmentBinding, on connection: SQLiteConnection, requireExisting: Bool = false
    ) throws {
        let redacted = intent.redacted()
        let rows = try connection.query("""
            SELECT id, operation_id, fencing_token, plan_hash, intent_json_redacted
            FROM operation_groups WHERE group_idempotency_key = ?
            """, bindings: [.text(binding.nodePlanSHA256)])
        if rows.isEmpty, !requireExisting {
            try store.operationGroups.insert(redacted, on: connection)
        } else if rows != [[redacted.id, redacted.operationID, redacted.fencingToken, redacted.planHash, redacted.intentJSONRedacted]] {
            throw ClusterAssignmentStateError.conflictingReplay
        }
    }

    package func placementUsage(
        on nodes: Set<UUID>, excluding project: UUID, authority: ClusterWorkerRemovalAuthority
    ) throws -> [PlacementUsage] {
        guard !nodes.isEmpty else { return [] }
        let nodeJSON = try Self.encode(nodes.map { $0.uuidString.lowercased() }.sorted())
        return try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try Self.requireAuthority(authority, on: connection)
                return try connection.query("""
                    SELECT start.project_uuid, start.canonical_manifest, start.placement_map_json,
                           start.execution_options_json, json_group_array(placement.node_uuid)
                    FROM cluster_operation_groups AS start
                    JOIN cluster_assignments AS placement USING (cluster_operation_uuid)
                    WHERE start.direction = 'start' AND start.lifecycle_command = 'up' AND start.project_uuid <> ?
                        AND lower(json_extract(start.execution_options_json, '$.clusterUUID')) = ?
                        AND COALESCE(json_extract(start.execution_options_json, '$.initialUpVersion'), 1) != 2
                        AND placement.node_uuid IN (SELECT value FROM json_each(?))
                        AND NOT EXISTS (
                            SELECT 1 FROM cluster_superseded_stops AS drain
                            WHERE drain.project_uuid = start.project_uuid AND drain.source_node_uuid = placement.node_uuid
                                AND drain.state = 'completed'
                                AND lower(json_extract(drain.reservation_json, '$.previousOperation')) = start.cluster_operation_uuid
                        )
                        AND NOT EXISTS (
                            SELECT 1 FROM cluster_operation_groups AS teardown
                            JOIN cluster_assignments AS stopped USING (cluster_operation_uuid)
                            WHERE teardown.project_uuid = start.project_uuid AND teardown.direction = 'teardown'
                                AND teardown.lifecycle_command = 'down' AND stopped.node_uuid = placement.node_uuid
                                AND stopped.state = 'executed'
                                AND lower(json_extract(teardown.execution_options_json, '$.previousOperationUUID')) = start.cluster_operation_uuid
                        )
                    GROUP BY start.cluster_operation_uuid
                    ORDER BY start.project_uuid
                    """, bindings: [Self.key(project), Self.key(authority.clusterUUID), .text(nodeJSON)]).map { row in
                    guard let project = Self.uuid(row[0]), let manifest = row[1], let placements = row[2],
                          let options = row[3], let occupied = row[4] else { throw ClusterAssignmentStateError.invalidBinding }
                    let decoded = try JSONDecoder().decode(Options.self, from: Data(options.utf8))
                    let assignedNodes = try JSONDecoder().decode(Set<UUID>.self, from: Data(occupied.utf8))
                    return PlacementUsage(
                        projectUUID: project, subject: decoded.subject,
                        inputs: try ClusterAssignmentRecoveryInputs(canonicalManifest: manifest, canonicalPlacementMapJSON: placements),
                        nodes: assignedNodes
                    )
                }
            }
        }
    }

    package func hasUnsettledDisruptions(project: UUID) throws -> Bool {
        try store.withValidatedConnection(readOnly: true) { connection in
            try Self.hasUnsettledDisruptions(project: project, on: connection)
        }
    }

    static func hasUnsettledDisruptions(project: UUID, on connection: SQLiteConnection) throws -> Bool {
        if try hasUnfinishedDrain(project: project, on: connection) { return true }
        return !(try connection.query("""
            SELECT 1 FROM cluster_disruption_permits permits
            JOIN cluster_operation_groups operations USING (cluster_operation_uuid)
            WHERE operations.project_uuid = ? AND permits.completed_at_ms IS NULL LIMIT 1
            """, bindings: [key(project)]).isEmpty)
    }

    package func hasUnfinishedDrain(project: UUID) throws -> Bool {
        try store.withValidatedConnection(readOnly: true) { try Self.hasUnfinishedDrain(project: project, on: $0) }
    }

    static func hasUnfinishedDrain(project: UUID, on connection: SQLiteConnection) throws -> Bool {
        try !connection.query(unfinishedDrains + " AND stop.project_uuid = ? LIMIT 1", bindings: [key(project)]).isEmpty
    }

    static func hasUnfinishedDrain(source: UUID, on connection: SQLiteConnection) throws -> Bool {
        try !connection.query(unfinishedDrains + " AND stop.source_node_uuid = ? LIMIT 1", bindings: [key(source)]).isEmpty
    }

    private static let unfinishedDrains = """
        SELECT 1 FROM cluster_superseded_stops AS stop
        JOIN cluster_operation_groups AS run ON run.cluster_operation_uuid = stop.operation_uuid
        WHERE (stop.state = 'pending' OR (
            stop.state = 'completed' AND json_extract(run.execution_options_json, '$.initialUpVersion') = 0
        ))
        """

    package func hasTeardown(project: UUID) throws -> Bool {
        try store.withValidatedConnection(readOnly: true) { connection in
            try Self.hasTeardown(project: project, on: connection)
        }
    }

    static func hasTeardown(project: UUID, on connection: SQLiteConnection) throws -> Bool {
        try !connection.query("""
            SELECT 1 FROM cluster_operation_groups
            WHERE project_uuid = ? AND direction = 'teardown' AND lifecycle_command = 'down' LIMIT 1
            """, bindings: [key(project)]).isEmpty
    }

    package func recoveryProjects(after cursor: UUID?, authority: ClusterWorkerRemovalAuthority) throws -> (projects: [UUID], hasMore: Bool) {
        let pageSize = 8
        return try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try Self.requireAuthority(authority, on: connection)
                let projects = try connection.query("""
                    SELECT project_uuid FROM cluster_operation_groups AS operation
                    WHERE direction = 'start' AND lifecycle_command = 'up' AND project_uuid > ?
                        AND json_extract(execution_options_json, '$.initialUpVersion') = 1
                        AND json_type(execution_options_json, '$.recoveryAuthorization') = 'object'
                        AND lower(json_extract(execution_options_json, '$.clusterUUID')) = ?
                        AND json_extract(execution_options_json, '$.authoritySHA256') = ?
                        AND json_extract(execution_options_json, '$.certificateGeneration') = ?
                        AND json_extract(execution_options_json, '$.membershipEpoch') = ?
                        AND EXISTS (
                            SELECT 1 FROM cluster_assignments AS assignment
                            WHERE assignment.cluster_operation_uuid = operation.cluster_operation_uuid AND assignment.state <> 'executed'
                        )
                    ORDER BY project_uuid LIMIT ?
                    """, bindings: [
                        .text(cursor?.uuidString.lowercased() ?? ""), Self.key(authority.clusterUUID),
                        .text(authority.authoritySHA256), .int64(authority.authorityGeneration), .int64(authority.membershipEpoch),
                        .int(pageSize + 1)
                    ]).map { row in
                        guard let project = Self.uuid(row[0]) else { throw ClusterAssignmentStateError.invalidBinding }
                        return project
                    }
                return (Array(projects.prefix(pageSize)), projects.count > pageSize)
            }
        }
    }

    package func record(
        operation: UUID, project: UUID, node: UUID, outcome: Outcome, authority: ClusterWorkerRemovalAuthority,
        latencyMilliseconds: UInt64? = nil
    ) throws {
        try store.withValidatedConnection { connection in
            try connection.transaction {
                try Self.requireAuthority(authority, on: connection)
                guard try !Self.hasTeardown(project: project, on: connection), let row = try connection.query("""
                    SELECT execution_options_json, node_outcomes_json FROM cluster_operation_groups
                    WHERE cluster_operation_uuid = ? AND project_uuid = ? AND direction = 'start' AND lifecycle_command = 'up'
                    """, bindings: [Self.key(operation), Self.key(project)]).first,
                      let optionsJSON = row[0], let outcomesJSON = row[1],
                      try JSONDecoder().decode(Options.self, from: Data(optionsJSON.utf8)).matches(authority) else {
                    throw ClusterAssignmentStateError.staleAssignment
                }
                var outcomes = try JSONDecoder().decode([String: Outcome].self, from: Data(outcomesJSON.utf8))
                let nodeID = node.uuidString.lowercased()
                guard let existing = outcomes[nodeID], try connection.query("""
                    SELECT state FROM cluster_assignments WHERE cluster_operation_uuid = ? AND node_uuid = ?
                    """, bindings: [Self.key(operation), Self.key(node)]) == [[existing.status.rawValue]] else {
                    throw ClusterAssignmentStateError.staleAssignment
                }
                guard existing.status != .executed || outcome.status == .executed else {
                    throw ClusterAssignmentStateError.conflictingReplay
                }
                if existing == outcome || existing.status == .executed { return }
                if node == authority.controlNodeUUID && outcome.status == .executed {
                    try Self.requireVerifiedControlUp(operation: operation, project: project, node: node, on: connection)
                }
                outcomes[nodeID] = outcome
                try connection.run("""
                    UPDATE cluster_assignments SET state = ? WHERE cluster_operation_uuid = ? AND node_uuid = ?
                    """, bindings: [.text(outcome.status.rawValue), Self.key(operation), Self.key(node)])
                try connection.run("""
                    UPDATE cluster_operation_groups SET node_outcomes_json = ? WHERE cluster_operation_uuid = ?
                    """, bindings: [.text(try Self.encode(outcomes)), Self.key(operation)])
                if outcome.status == .executed {
                    try EventLedger.insertAssignmentCompletion(operation: operation, node: node, timestamp: Date(),
                        latencyMilliseconds: latencyMilliseconds, on: connection)
                }
            }
        }
    }

    private static func requireVerifiedControlUp(
        operation: UUID, project: UUID, node: UUID, on connection: SQLiteConnection
    ) throws {
        let receipt = try connection.query("""
            SELECT 1
            FROM cluster_assignments AS assignment
            JOIN projects AS project ON project.resource_uuid = assignment.project_uuid
            JOIN operation_groups AS saga ON saga.project_id = project.id
                AND saga.operation_id = assignment.cluster_operation_uuid
                AND saga.group_idempotency_key = assignment.node_plan_sha256
                AND saga.plan_hash = assignment.node_plan_sha256
                AND saga.fencing_token = assignment.fencing_token
            WHERE assignment.cluster_operation_uuid = ? AND assignment.project_uuid = ? AND assignment.node_uuid = ?
                AND saga.group_kind = 'lifecycle-v1' AND saga.planned_action_type = 'up'
                AND saga.status = 'succeeded' AND saga.checkpoint = 'verified'
                AND saga.lock_owner IS NULL AND saga.lock_expires_at IS NULL
            """, bindings: [key(operation), key(project), key(node)])
        guard receipt == [["1"]] else { throw ClusterAssignmentStateError.staleAssignment }
    }

    static func load(project: UUID, on connection: SQLiteConnection) throws -> Entry? {
        let rows = try connection.query("""
            SELECT cluster_operation_uuid, cluster_plan_sha256, canonical_manifest, placement_map_json,
                execution_options_json, node_outcomes_json
            FROM cluster_operation_groups WHERE project_uuid = ? AND direction = 'start' AND lifecycle_command = 'up'
                AND json_extract(execution_options_json, '$.initialUpVersion') = 1
            LIMIT 2
            """, bindings: [key(project)])
        guard let row = rows.first else { return nil }
        guard rows.count == 1, let operation = uuid(row[0]), let hash = row[1], let manifest = row[2],
              let placement = row[3], let optionsJSON = row[4], let outcomesJSON = row[5] else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        let inputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: manifest, canonicalPlacementMapJSON: placement)
        let manifestHash = inputs.manifestSHA256
        let placementHash = inputs.placementMapSHA256
        let options = try JSONDecoder().decode(Options.self, from: Data(optionsJSON.utf8))
        let savedOutcomes = try JSONDecoder().decode([String: Outcome].self, from: Data(outcomesJSON.utf8))
        var assignments: [UUID: ClusterAssignmentBinding] = [:]
        var outcomes: [UUID: Outcome] = [:]
        for assignment in try connection.query("""
            SELECT node_uuid, assignment_uuid, fencing_token, generation, manifest_sha256, slice_sha256, node_plan_sha256, state
            FROM cluster_assignments WHERE cluster_operation_uuid = ? AND project_uuid = ?
            """, bindings: [key(operation), key(project)]) {
            guard let node = uuid(assignment[0]), let identifier = uuid(assignment[1]), let fence = uuid(assignment[2]),
                  let generation = assignment[3].flatMap(Int64.init), let manifestSHA = assignment[4], let sliceSHA = assignment[5],
                  let planSHA = assignment[6], let outcome = savedOutcomes[node.uuidString.lowercased()],
                  outcome.status.rawValue == assignment[7], manifestSHA == manifestHash, sliceSHA == placementHash else {
                throw ClusterAssignmentStateError.invalidBinding
            }
            let binding = try ClusterAssignmentBinding(
                assignmentUUID: identifier, projectUUID: project, generation: generation, fencingToken: fence,
                manifestSHA256: manifestSHA, placementMapSHA256: sliceSHA, nodePlanSHA256: planSHA
            )
            assignments[node] = binding
            outcomes[node] = outcome
        }
        guard !assignments.isEmpty, outcomes.count == savedOutcomes.count else { throw ClusterAssignmentStateError.invalidBinding }
        return Entry(operationUUID: operation, projectUUID: project, planSHA256: hash,
                     inputs: inputs, options: options, assignments: assignments, outcomes: outcomes)
    }

    static func requireAuthority(_ authority: ClusterWorkerRemovalAuthority, on connection: SQLiteConnection) throws {
        guard try ClusterWorkerRemovalRepository.controlAuthority(connection) == authority else {
            throw ClusterAssignmentStateError.invalidAuthority
        }
    }

    static func encodeOutcomes(_ outcomes: [UUID: Outcome]) throws -> String {
        try encode(Dictionary(uniqueKeysWithValues: outcomes.map { ($0.key.uuidString.lowercased(), $0.value) }))
    }

    static func encode<T: Encodable>(_ value: T) throws -> String {
        try String(decoding: ControlPlaneCanonicalJSON.encode(value), as: UTF8.self)
    }

    static func key(_ value: UUID) -> SQLiteValue { .text(value.uuidString.lowercased()) }
    private static func uuid(_ value: String?) -> UUID? { value.flatMap(UUID.init(uuidString:)) }
}

extension ClusterInitialUpJournal {
    package struct Teardown: Equatable, Sendable {
        package let entry: Entry
        package let previousOperationUUID: UUID
        package let nextWave: Int
        package let verifiedNodesInWave: Set<UUID>
    }

    private struct TeardownScope: Codable, Equatable {
        let previousOperationUUID: UUID
        let scheduleSHA256: String
        let options: Options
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
        operatorGeneration: Int? = nil, controlIntent: OperationGroupRecord? = nil
    ) throws -> Teardown {
        let project = previous.projectUUID
        let nodes = Set(assignments.keys)
        let control = authority.controlNodeUUID
        guard previous.options.matches(authority), options.matches(authority), options.recoveryAuthorization == nil,
              previous.outcomes.values.allSatisfy({ $0.status == .executed }),
              operation != previous.operationUUID, nodes == Set(previous.assignments.keys), nodes.subtracting([control]) == Set(leaves.keys),
              (controlIntent != nil) == nodes.contains(control), (options.controlManifestPath != nil) == nodes.contains(control),
              options.controlManifestPath == previous.options.controlManifestPath, planSHA256.wholeMatch(of: /[0-9a-f]{64}/) != nil,
              let now = ClusterNodeRepository.milliseconds(Date()) else { throw ClusterAssignmentStateError.invalidBinding }
        if let controlIntent, let binding = assignments[control] {
            try Self.validateControlIntent(controlIntent, command: "down", binding: binding, operation: operation)
        }
        try schedule.requireMatchingPlacements(in: previous.inputs, project: project, nodes: nodes)
        for (node, binding) in assignments {
            guard let prior = previous.assignments[node], prior.generation < Int64.max, binding.generation == prior.generation + 1,
                  binding.assignmentUUID != prior.assignmentUUID, binding.fencingToken != prior.fencingToken,
                  binding.projectUUID == project else { throw ClusterAssignmentStateError.invalidBinding }
            try previous.inputs.requireMatching(binding)
        }
        let scope = TeardownScope(previousOperationUUID: previous.operationUUID, scheduleSHA256: try schedule.sha256(), options: options)
        return try store.withValidatedConnection { connection in
            try connection.transaction {
                try Self.requireAuthority(authority, on: connection)
                try Self.requireCurrentOperator(options.subject, generation: operatorGeneration, on: connection)
                guard try Self.load(project: project, on: connection) == previous else { throw ClusterAssignmentStateError.staleAssignment }
                if let saved = try Self.loadTeardown(previous, schedule: schedule, authority: authority, on: connection) {
                    guard saved.entry.operationUUID == operation, saved.entry.planSHA256 == planSHA256,
                          saved.entry.options == options, saved.entry.assignments == assignments else {
                        throw ClusterAssignmentStateError.conflictingReplay
                    }
                    if let controlIntent, let binding = assignments[control] {
                        try persistControlIntent(controlIntent, binding: binding, on: connection, requireExisting: true)
                    }
                    return saved
                }
                guard try !Self.hasUnsettledDisruptions(project: project, on: connection) else {
                    throw ClusterAssignmentStateError.staleAssignment
                }
                for (node, leaf) in leaves {
                    try ClusterWorkerRemovalRepository.requireActiveWorker(
                        node, authority: authority, presentedLeaf: .server(leaf), nowMilliseconds: now, on: connection
                    )
                }
                try connection.run("""
                    INSERT INTO cluster_operation_groups (
                        cluster_operation_uuid, project_uuid, cluster_plan_sha256, direction, lifecycle_command,
                        canonical_manifest, placement_map_json, execution_options_json, node_outcomes_json
                    ) VALUES (?, ?, ?, 'teardown', 'down', ?, ?, ?, ?)
                    """, bindings: [
                        Self.key(operation), Self.key(project), .text(planSHA256), .text(previous.inputs.canonicalManifest),
                        .text(previous.inputs.canonicalPlacementMapJSON), .text(try Self.encode(scope)), .text(try Self.encode(TeardownProgress()))
                    ])
                for (node, binding) in assignments {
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
                }
                if let controlIntent, let binding = assignments[control] {
                    try persistControlIntent(controlIntent, binding: binding, on: connection)
                }
                guard let saved = try Self.loadTeardown(previous, schedule: schedule, authority: authority, on: connection) else {
                    throw ClusterAssignmentStateError.invalidBinding
                }
                return saved
            }
        }
    }

    package func loadTeardown(
        project: UUID, schedule: ClusterDownReplicaSchedule, authority: ClusterWorkerRemovalAuthority
    ) throws -> Teardown? {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try Self.requireAuthority(authority, on: connection)
                guard let previous = try Self.load(project: project, on: connection), previous.options.matches(authority) else { return nil }
                return try Self.loadTeardown(previous, schedule: schedule, authority: authority, on: connection)
            }
        }
    }

    package func requireControlTeardownAssignment(
        binding: ClusterAssignmentBinding, operation: UUID, predecessor: ClusterAssignmentBinding,
        previousOperation: UUID, wave: Int, schedule: ClusterDownReplicaSchedule, manifestPath: String,
        authority: ClusterWorkerRemovalAuthority, operatorGeneration: Int? = nil
    ) throws -> ClusterAcceptedAssignment {
        let node = authority.controlNodeUUID
        guard schedule.waves.indices.contains(wave), schedule.waves[wave].contains(where: { $0.nodeUUID == node }) else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        return try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try Self.requireAuthority(authority, on: connection)
                guard let previous = try Self.load(project: binding.projectUUID, on: connection), previous.options.matches(authority),
                      previous.operationUUID == previousOperation, previous.assignments[node] == predecessor,
                      let saved = try Self.loadTeardown(previous, schedule: schedule, authority: authority, on: connection),
                      saved.entry.operationUUID == operation, saved.entry.assignments[node] == binding,
                      saved.entry.options.controlManifestPath == manifestPath,
                      saved.nextWave == wave, !saved.verifiedNodesInWave.contains(node) else {
                    throw ClusterAssignmentStateError.staleAssignment
                }
                try Self.requireCurrentOperator(saved.entry.options.subject, generation: operatorGeneration, on: connection)
                let intents = try connection.query("""
                    SELECT 1 FROM operation_groups
                    WHERE group_kind = 'lifecycle-v1' AND planned_action_type = 'down' AND group_idempotency_key = ?
                        AND plan_hash = ? AND operation_id = ? AND fencing_token = ? LIMIT 2
                    """, bindings: [.text(binding.nodePlanSHA256), .text(binding.nodePlanSHA256), Self.key(operation), Self.key(binding.fencingToken)])
                guard intents == [["1"]] else { throw ClusterAssignmentStateError.staleAssignment }
                return ClusterAcceptedAssignment(binding: binding, inputs: saved.entry.inputs, nodeUUID: node,
                                                 controlNodeUUID: node, clusterOperationUUID: operation)
            }
        }
    }

    package func recordTeardownReceipt(
        operation: UUID, wave: Int, node: UUID, binding: ClusterAssignmentBinding, placements: Set<UUID>,
        leaf: String, schedule: ClusterDownReplicaSchedule, authority: ClusterWorkerRemovalAuthority, operatorGeneration: Int? = nil,
        latencyMilliseconds: UInt64? = nil
    ) throws -> Teardown {
        let timestamp = Date()
        guard schedule.waves.indices.contains(wave), let now = ClusterNodeRepository.milliseconds(timestamp) else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        let receipts = schedule.waves[wave].filter { $0.nodeUUID == node }
        guard !receipts.isEmpty, placements == Set(receipts.map(\.placementID)) else { throw ClusterAssignmentStateError.invalidBinding }
        return try store.withValidatedConnection { connection in
            try connection.transaction {
                try ClusterWorkerRemovalRepository.requireActiveWorker(
                    node, authority: authority, presentedLeaf: .server(leaf), nowMilliseconds: now, on: connection
                )
                guard let previous = try Self.load(project: binding.projectUUID, on: connection), previous.options.matches(authority),
                      let saved = try Self.loadTeardown(previous, schedule: schedule, authority: authority, on: connection), saved.entry.operationUUID == operation,
                      saved.entry.assignments[node] == binding, wave <= saved.nextWave else {
                    throw ClusterAssignmentStateError.staleAssignment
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
                guard let result = try Self.loadTeardown(previous, schedule: schedule, authority: authority, on: connection) else {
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

    private static func loadTeardown(
        _ previous: Entry, schedule: ClusterDownReplicaSchedule, authority: ClusterWorkerRemovalAuthority, on connection: SQLiteConnection
    ) throws -> Teardown? {
        guard let (entry, scope, progress) = try readTeardownEntry(previous, authority: authority, on: connection) else { return nil }
        let nodes = Set(previous.assignments.keys)
        guard scope.scheduleSHA256 == (try schedule.sha256()) else { throw ClusterAssignmentStateError.invalidBinding }
        try schedule.requireMatchingPlacements(in: previous.inputs, project: previous.projectUUID, nodes: nodes)
        let pending = try progress.pendingNodes(in: schedule)
        guard entry.outcomes.allSatisfy({ pending.contains($0.key) ? $0.value.status == .pending : $0.value.status == .executed }) else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        return Teardown(entry: entry, previousOperationUUID: previous.operationUUID, nextWave: progress.nextWave,
                        verifiedNodesInWave: Set(progress.verifiedNodes))
    }

    static func teardownEntryForStatus(
        _ previous: Entry, authority: ClusterWorkerRemovalAuthority, on connection: SQLiteConnection
    ) throws -> Entry? {
        try readTeardownEntry(previous, authority: authority, on: connection, allowsHistoricalEpoch: true)?.0
    }

    private static func readTeardownEntry(
        _ previous: Entry, authority: ClusterWorkerRemovalAuthority, on connection: SQLiteConnection,
        allowsHistoricalEpoch: Bool = false
    ) throws -> (Entry, TeardownScope, TeardownProgress)? {
        let project = previous.projectUUID
        let rows = try connection.query("""
            SELECT cluster_operation_uuid, cluster_plan_sha256, canonical_manifest, placement_map_json,
                   execution_options_json, node_outcomes_json
            FROM cluster_operation_groups WHERE project_uuid = ? AND direction = 'teardown' AND lifecycle_command = 'down'
            LIMIT 2
            """, bindings: [key(project)])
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
