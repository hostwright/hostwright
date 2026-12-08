import Foundation
import HostwrightManifest

extension ClusterInitialUpJournal {
    package struct ReplacementReservation: Codable, Equatable, Sendable {
        package struct Destination: Codable, Equatable, Sendable {
            package let node: UUID
            package let binding: ClusterAssignmentBinding
            package let serverSHA256: String?
            package let pin: ClusterNodeRepository.PlacementPin

            package init(node: UUID, binding: ClusterAssignmentBinding, serverSHA256: String?, pin: ClusterNodeRepository.PlacementPin) {
                self.node = node
                self.binding = binding
                self.serverSHA256 = serverSHA256
                self.pin = pin
            }
        }

        package let loss: ReplacementLoss
        package let sourceAssignment: UUID
        package let sourceFence: UUID
        package let sourceOperation: UUID
        package let destinationOperation: UUID
        package let destinationPlanSHA256: String
        package let destinations: [Destination]
        package let peers: [DrainReservation.RetainedPeer]
        package let controlManifestPath: String?

        package init(
            loss: ReplacementLoss, sourceAssignment: UUID, sourceFence: UUID, sourceOperation: UUID,
            destinationOperation: UUID, destinationPlanSHA256: String,
            destinations: [Destination], peers: [DrainReservation.RetainedPeer], controlManifestPath: String? = nil
        ) {
            self.loss = loss
            self.sourceAssignment = sourceAssignment
            self.sourceFence = sourceFence
            self.sourceOperation = sourceOperation
            self.destinationOperation = destinationOperation
            self.destinationPlanSHA256 = destinationPlanSHA256
            self.destinations = destinations.sorted { $0.node.uuidString < $1.node.uuidString }
            self.peers = peers.sorted { $0.node.uuidString < $1.node.uuidString }
            self.controlManifestPath = controlManifestPath
        }

        package var sourceGeneration: Int64 { loss.predecessor.generation + 1 }
        package var retainsSource: Bool { sourceOperation == destinationOperation }
    }

    package struct SavedReplacement: Sendable {
        package let reservation: ReplacementReservation
        package let previous: Entry
        package let inputs: ClusterAssignmentRecoveryInputs
        package let delegatedImageTrust: [String: ClusterDelegatedImageTrustBundle]?
        package let outcomes: [UUID: Outcome]
        package let sourceStopSHA256: String?

        package var destinationsExecuted: Bool {
            reservation.destinations.allSatisfy { outcomes[$0.node]?.status == .executed }
        }

        package var peersVerified: Bool {
            reservation.peers.allSatisfy { outcomes[$0.node]?.status == .executed }
        }
    }

    package func reserveReplacement(
        _ reservation: ReplacementReservation, inputs: ClusterAssignmentRecoveryInputs, previous: Entry,
        delegatedImageTrust: [String: ClusterDelegatedImageTrustBundle]?, authority: ClusterWorkerRemovalAuthority,
        now: Date = Date()
    ) throws -> SavedReplacement {
        let project = previous.projectUUID
        let loss = reservation.loss
        guard let timestamp = ClusterNodeRepository.milliseconds(now), loss.predecessor.generation < Int64.max,
              loss.previousOperation == previous.operationUUID, loss.predecessor == previous.assignments[loss.source],
              reservation.sourceOperation != previous.operationUUID, reservation.destinationOperation != previous.operationUUID,
              reservation.sourceAssignment != loss.predecessor.assignmentUUID, reservation.sourceFence != loss.predecessor.fencingToken,
              reservation.destinationPlanSHA256.wholeMatch(of: /[0-9a-f]{64}/) != nil else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        try Self.validateReplacementPlacement(reservation, inputs: inputs, previous: previous, control: authority.controlNodeUUID)
        let options = Options(authority: authority, subject: previous.options.subject, timeoutSeconds: previous.options.timeoutSeconds,
            parallelism: previous.options.parallelism, delegatedImageTrust: delegatedImageTrust,
            controlManifestPath: reservation.controlManifestPath, sourceManifestPath: previous.options.sourceManifestPath)
        let participants = reservation.destinations.map(\.node) + reservation.peers.map(\.node)
        let outcomes = Dictionary(uniqueKeysWithValues: participants.map { ($0, Outcome(status: .pending)) })
        return try store.withValidatedConnection { connection in
            try connection.transaction {
                guard try Self.replacementLoss(previous, source: loss.source, authority: authority, timestamp: timestamp, on: connection) == loss else {
                    throw ClusterAssignmentStateError.staleAssignment
                }
                try ClusterNodeRepository.requirePlacementPins(
                    Dictionary(uniqueKeysWithValues: reservation.destinations.map { ($0.node, $0.pin) }),
                    controlNode: authority.controlNodeUUID, on: connection
                )
                for destination in reservation.destinations {
                    guard try Self.nextAssignmentGeneration(project: project, node: destination.node, on: connection)
                            == destination.binding.generation else { throw ClusterAssignmentStateError.staleAssignment }
                    if let leaf = destination.serverSHA256 {
                        try ClusterWorkerRemovalRepository.requireActiveWorker(destination.node, authority: authority,
                            presentedLeaf: .server(leaf), nowMilliseconds: timestamp, on: connection)
                    }
                }
                for peer in reservation.peers {
                    try ClusterWorkerRemovalRepository.requireActiveWorker(peer.node, authority: authority,
                        presentedLeaf: .server(peer.serverSHA256), nowMilliseconds: timestamp, on: connection)
                }

                try connection.run("""
                    INSERT INTO cluster_operation_groups (
                        cluster_operation_uuid, project_uuid, cluster_plan_sha256, direction, lifecycle_command,
                        canonical_manifest, placement_map_json, execution_options_json, node_outcomes_json
                    ) VALUES (?, ?, ?, 'start', 'up', ?, ?, json_set(?, '$.initialUpVersion', 0), ?)
                    """, bindings: [
                        Self.key(reservation.destinationOperation), Self.key(project), .text(reservation.destinationPlanSHA256),
                        .text(inputs.canonicalManifest), .text(inputs.canonicalPlacementMapJSON), .text(try Self.encode(options)),
                        .text(try Self.encodeOutcomes(outcomes))
                    ])
                for target in reservation.destinations {
                    try Self.insertDrainAssignment(target.binding, node: target.node, operation: reservation.destinationOperation,
                                                   status: .pending, on: connection)
                }
                for peer in reservation.peers {
                    try Self.insertDrainAssignment(peer.binding, node: peer.node, operation: reservation.destinationOperation,
                                                   status: .pending, on: connection)
                }
                try connection.run("""
                    INSERT INTO cluster_superseded_stops (
                        operation_uuid, source_node_uuid, project_uuid, assignment_uuid, generation, fencing_token,
                        manifest_sha256, placement_map_sha256, reservation_json, state
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 'pending')
                    """, bindings: [
                        Self.key(reservation.destinationOperation), Self.key(loss.source), Self.key(project),
                        Self.key(reservation.sourceAssignment), .int64(reservation.sourceGeneration), Self.key(reservation.sourceFence),
                        .text(inputs.manifestSHA256), .text(inputs.placementMapSHA256), .text(try Self.encode(reservation))
                    ])
                return SavedReplacement(reservation: reservation, previous: previous, inputs: inputs,
                    delegatedImageTrust: delegatedImageTrust, outcomes: outcomes, sourceStopSHA256: nil)
            }
        }
    }

    package func loadReplacement(project: UUID, authority: ClusterWorkerRemovalAuthority) throws -> SavedReplacement? {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try Self.loadReplacement(project: project, authority: authority, on: connection)
            }
        }
    }

    static func loadReplacement(
        project: UUID, authority: ClusterWorkerRemovalAuthority, on connection: SQLiteConnection
    ) throws -> SavedReplacement? {
        try requireAuthority(authority, on: connection)
        let rows = try connection.query("""
            SELECT stop.reservation_json, run.canonical_manifest, run.placement_map_json, run.execution_options_json,
                   run.node_outcomes_json, stop.stop_plan_sha256, run.cluster_operation_uuid, run.cluster_plan_sha256,
                   stop.source_node_uuid, stop.assignment_uuid, stop.generation, stop.fencing_token
            FROM cluster_superseded_stops AS stop JOIN cluster_operation_groups AS run ON run.cluster_operation_uuid = stop.operation_uuid
            WHERE stop.project_uuid = ? AND stop.state = 'pending' AND json_type(stop.reservation_json, '$.loss') = 'object'
                AND run.project_uuid = stop.project_uuid AND run.direction = 'start' AND run.lifecycle_command = 'up'
                AND json_extract(run.execution_options_json, '$.initialUpVersion') = 0
            LIMIT 2
            """, bindings: [key(project)])
        guard let row = rows.first else { return nil }
        guard rows.count == 1, let document = row[0], let manifest = row[1], let placement = row[2],
              let optionsData = row[3], let outcomeData = row[4], let previous = try load(project: project, on: connection) else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        let reservation = try JSONDecoder().decode(ReplacementReservation.self, from: Data(document.utf8))
        let options = try JSONDecoder().decode(Options.self, from: Data(optionsData.utf8))
        let encodedOutcomes = try JSONDecoder().decode([String: Outcome].self, from: Data(outcomeData.utf8))
        guard reservation.loss.predecessor.generation < Int64.max, previous.options.matches(authority),
              previous.operationUUID == reservation.loss.previousOperation,
              previous.assignments[reservation.loss.source] == reservation.loss.predecessor,
              options.clusterUUID == authority.clusterUUID, options.authoritySHA256 == authority.authoritySHA256,
              options.certificateGeneration == authority.authorityGeneration, options.membershipEpoch == authority.membershipEpoch,
              options.controlManifestPath == reservation.controlManifestPath,
              reservation.destinationOperation.uuidString.lowercased() == row[6], reservation.destinationPlanSHA256 == row[7],
              reservation.loss.source.uuidString.lowercased() == row[8], reservation.sourceAssignment.uuidString.lowercased() == row[9],
              String(reservation.sourceGeneration) == row[10], reservation.sourceFence.uuidString.lowercased() == row[11] else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        let inputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: manifest, canonicalPlacementMapJSON: placement)
        let bindings = reservation.destinations.map { ($0.node, $0.binding) } + reservation.peers.map { ($0.node, $0.binding) }
        guard Set(bindings.map(\.0)).count == bindings.count, encodedOutcomes.count == bindings.count else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        var outcomes: [UUID: Outcome] = [:]
        for (node, binding) in bindings {
            try inputs.requireMatching(binding)
            guard let outcome = encodedOutcomes[node.uuidString.lowercased()],
                  try connection.query("""
                      SELECT state FROM cluster_assignments WHERE cluster_operation_uuid = ? AND node_uuid = ? AND assignment_uuid = ?
                          AND project_uuid = ? AND generation = ? AND fencing_token = ? AND manifest_sha256 = ? AND slice_sha256 = ?
                          AND node_plan_sha256 = ?
                      """, bindings: [key(reservation.destinationOperation), key(node), key(binding.assignmentUUID), key(project),
                          .int64(binding.generation), key(binding.fencingToken), .text(binding.manifestSHA256),
                          .text(binding.placementMapSHA256), .text(binding.nodePlanSHA256)]) == [[outcome.status.rawValue]] else {
                throw ClusterAssignmentStateError.invalidBinding
            }
            outcomes[node] = outcome
        }
        return SavedReplacement(reservation: reservation, previous: previous, inputs: inputs,
            delegatedImageTrust: options.delegatedImageTrust, outcomes: outcomes, sourceStopSHA256: row[5])
    }

    package func recordReplacementParticipant(
        _ saved: SavedReplacement, node: UUID, operation: UUID, planSHA256: String, leaf: String?,
        outcome: Outcome, authority: ClusterWorkerRemovalAuthority, now: Date = Date()
    ) throws {
        let reservation = saved.reservation
        let project = saved.previous.projectUUID
        guard operation == reservation.destinationOperation, let timestamp = ClusterNodeRepository.milliseconds(now)
        else { throw ClusterAssignmentStateError.invalidBinding }
        let binding = reservation.destinations.first(where: { $0.node == node && $0.serverSHA256 == leaf })?.binding
            ?? reservation.peers.first(where: { $0.node == node && $0.serverSHA256 == leaf })?.binding
        guard let binding, binding.nodePlanSHA256 == planSHA256 else { throw ClusterAssignmentStateError.invalidBinding }
        try store.withValidatedConnection { connection in
            try connection.transaction {
                guard let current = try Self.loadReplacement(project: project, authority: authority, on: connection),
                      current.reservation == reservation, current.inputs == saved.inputs,
                      current.delegatedImageTrust == saved.delegatedImageTrust else {
                    throw ClusterAssignmentStateError.staleAssignment
                }
                if let leaf {
                    try ClusterWorkerRemovalRepository.requireActiveWorker(node, authority: authority, presentedLeaf: .server(leaf),
                        nowMilliseconds: timestamp, on: connection)
                } else {
                    guard node == authority.controlNodeUUID, reservation.controlManifestPath != nil else {
                        throw ClusterAssignmentStateError.invalidAuthority
                    }
                }
                if current.outcomes[node]?.status == .executed { return }
                var outcomes = current.outcomes
                outcomes[node] = outcome
                try connection.run("""
                    UPDATE cluster_assignments SET state = ?
                    WHERE cluster_operation_uuid = ? AND node_uuid = ? AND assignment_uuid = ?
                    """, bindings: [.text(outcome.status.rawValue), Self.key(operation), Self.key(node), Self.key(binding.assignmentUUID)])
                try connection.run("UPDATE cluster_operation_groups SET node_outcomes_json = ? WHERE cluster_operation_uuid = ?",
                                   bindings: [.text(try Self.encodeOutcomes(outcomes)), Self.key(operation)])
            }
        }
    }

    package struct ReplacementProgress: Encodable, Sendable {
        package struct SourceStop: Encodable, Sendable {
            let previousGeneration: Int64
            let fenceGeneration: Int64
            let planSHA256: String?
        }

        public let kind = "node.replacement.status"
        package let projectUUID: UUID
        package let sourceNodeUUID: UUID
        package let baseOperationUUID: UUID
        package let operationUUID: UUID
        package let status: String
        package let sourceStopStatus: String
        package let isolatedSourceStop: SourceStop
        package let nodeOutcomes: [String: Outcome.Status]
    }

    package func replacementProgress(
        project: UUID, source: UUID, authority: ClusterWorkerRemovalAuthority
    ) throws -> ReplacementProgress? {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try Self.requireAuthority(authority, on: connection)
                if let saved = try Self.loadReplacement(project: project, authority: authority, on: connection) {
                    guard saved.reservation.loss.source == source else { return nil }
                    return Self.replacementProgress(saved.reservation, outcomes: saved.outcomes, stop: saved.sourceStopSHA256, complete: false)
                }
                guard let active = try Self.load(project: project, on: connection), active.options.matches(authority) else { return nil }
                let rows = try connection.query("""
                    SELECT reservation_json, stop_plan_sha256, generation, assignment_uuid, fencing_token,
                           manifest_sha256, placement_map_sha256
                    FROM cluster_superseded_stops
                    WHERE operation_uuid = ? AND project_uuid = ? AND source_node_uuid = ?
                        AND state = 'completed' AND json_type(reservation_json, '$.loss') = 'object'
                    """, bindings: [Self.key(active.operationUUID), Self.key(project), Self.key(source)])
                guard let row = rows.first, let document = row[0], let stop = row[1] else { return nil }
                let reservation = try JSONDecoder().decode(ReplacementReservation.self, from: Data(document.utf8))
                guard reservation.loss.source == source, reservation.destinationOperation == active.operationUUID,
                      reservation.loss.predecessor.generation < Int64.max, String(reservation.sourceGeneration) == row[2],
                      reservation.sourceAssignment.uuidString.lowercased() == row[3], reservation.sourceFence.uuidString.lowercased() == row[4],
                      active.inputs.manifestSHA256 == row[5], active.inputs.placementMapSHA256 == row[6],
                      reservation.destinations.allSatisfy({ active.assignments[$0.node] == $0.binding && active.outcomes[$0.node]?.status == .executed }),
                      reservation.peers.allSatisfy({ active.assignments[$0.node] == $0.binding && active.outcomes[$0.node]?.status == .executed })
                else { throw ClusterAssignmentStateError.invalidBinding }
                if reservation.retainsSource {
                    guard let binding = active.assignments[source], binding.nodePlanSHA256 == stop,
                          binding.assignmentUUID == reservation.sourceAssignment, binding.generation == reservation.sourceGeneration,
                          binding.fencingToken == reservation.sourceFence, active.outcomes[source]?.status == .executed
                    else { throw ClusterAssignmentStateError.invalidBinding }
                } else if active.assignments[source] != nil {
                    throw ClusterAssignmentStateError.invalidBinding
                }
                return Self.replacementProgress(reservation, outcomes: active.outcomes, stop: stop, complete: true)
            }
        }
    }

    private static func replacementProgress(
        _ reservation: ReplacementReservation, outcomes: [UUID: Outcome], stop: String?, complete: Bool
    ) -> ReplacementProgress {
        let destinations = Dictionary(uniqueKeysWithValues: reservation.destinations.map {
            ($0.node.uuidString.lowercased(), outcomes[$0.node]?.status ?? .pending)
        })
        return ReplacementProgress(projectUUID: reservation.loss.predecessor.projectUUID, sourceNodeUUID: reservation.loss.source,
            baseOperationUUID: reservation.loss.previousOperation, operationUUID: reservation.destinationOperation,
            status: complete ? "completed" : "pending", sourceStopStatus: complete ? "verified" : "pending",
            isolatedSourceStop: .init(previousGeneration: reservation.loss.predecessor.generation,
                                     fenceGeneration: reservation.sourceGeneration, planSHA256: stop), nodeOutcomes: destinations)
    }

    package func replacementRecoveryProjects(
        after cursor: UUID?, authority: ClusterWorkerRemovalAuthority, now: Date = Date()
    ) throws -> (projects: [UUID], more: Bool) {
        guard let timestamp = ClusterNodeRepository.milliseconds(now) else { throw ClusterAssignmentStateError.invalidBinding }
        return try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                let enabled = try ClusterAutoReplacementPolicy.enabled(authority: authority, on: connection)
                let rows = try connection.query(ClusterHeartbeatRepository.conditionQuery + "\n" + """
                    SELECT operation.project_uuid
                    FROM cluster_operation_groups AS operation
                    WHERE operation.project_uuid > ? AND operation.direction = 'start' AND operation.lifecycle_command = 'up'
                        AND json_extract(operation.execution_options_json, '$.initialUpVersion') = 1
                        AND lower(json_extract(operation.execution_options_json, '$.clusterUUID')) = ?
                        AND json_extract(operation.execution_options_json, '$.authoritySHA256') = ?
                        AND json_extract(operation.execution_options_json, '$.membershipEpoch') = ?
                        AND json_extract(operation.execution_options_json, '$.certificateGeneration') = ?
                        AND (
                            EXISTS (SELECT 1 FROM cluster_superseded_stops AS stop
                                    WHERE stop.project_uuid = operation.project_uuid AND stop.state = 'pending'
                                      AND json_type(stop.reservation_json, '$.loss') = 'object')
                            OR (? = 1 AND EXISTS (
                                SELECT 1 FROM cluster_assignments AS assigned JOIN roster ON roster.node_uuid = assigned.node_uuid
                                WHERE assigned.cluster_operation_uuid = operation.cluster_operation_uuid AND assigned.state = 'executed'
                                    AND roster.role = 'worker' AND roster.current_condition = 'Unknown' AND roster.current_generation = 1
                                    AND roster.revoked_at_ms IS NULL AND roster.requires_reauthorization = 0
                                    AND json_extract(roster.capacity_report_json, '$.productVersion') = roster.product_version
                                    AND roster.receipt_ms IS NOT NULL AND roster.now_ms - roster.receipt_ms >= roster.heartbeat_unknown_ms
                            ))
                        )
                    ORDER BY operation.project_uuid LIMIT 9
                    """, bindings: ClusterHeartbeatRepository.conditionBindings(now: timestamp) +
                        [cursor.map(Self.key) ?? .text(""), Self.key(authority.clusterUUID), .text(authority.authoritySHA256),
                         .int64(authority.membershipEpoch), .int64(authority.authorityGeneration), .bool(enabled)])
                let projects = try rows.prefix(8).map { row in
                    guard let project = row[0].flatMap(UUID.init(uuidString:)) else { throw ClusterAssignmentStateError.invalidBinding }
                    return project
                }
                return (projects, rows.count > projects.count)
            }
        }
    }

    package func recordReplacementSourcePlan(
        _ saved: SavedReplacement, planSHA256: String, authority: ClusterWorkerRemovalAuthority, now: Date = Date()
    ) throws {
        guard planSHA256.wholeMatch(of: /[0-9a-f]{64}/) != nil, let timestamp = ClusterNodeRepository.milliseconds(now)
        else { throw ClusterAssignmentStateError.invalidBinding }
        try store.withValidatedConnection { connection in
            try connection.transaction {
                let current = try Self.requireReplacementCleanup(saved, authority: authority, timestamp: timestamp, on: connection)
                if let existing = current.sourceStopSHA256 {
                    guard existing == planSHA256 else { throw ClusterAssignmentStateError.conflictingReplay }
                    return
                }
                try connection.run("""
                    UPDATE cluster_superseded_stops SET stop_plan_sha256 = ?
                    WHERE operation_uuid = ? AND state = 'pending' AND stop_plan_sha256 IS NULL
                    """, bindings: [.text(planSHA256), Self.key(saved.reservation.destinationOperation)])
                guard try connection.query("SELECT changes()") == [["1"]] else { throw ClusterAssignmentStateError.staleAssignment }
            }
        }
    }

    package func finishReplacement(
        _ saved: SavedReplacement, sourceBinding: ClusterAssignmentBinding, operation: UUID, finalPlanSHA256: String,
        authority: ClusterWorkerRemovalAuthority, now: Date = Date()
    ) throws {
        let reservation = saved.reservation
        guard operation == reservation.sourceOperation, sourceBinding.assignmentUUID == reservation.sourceAssignment,
              sourceBinding.fencingToken == reservation.sourceFence, sourceBinding.generation == reservation.sourceGeneration,
              sourceBinding.projectUUID == saved.previous.projectUUID, finalPlanSHA256.wholeMatch(of: /[0-9a-f]{64}/) != nil,
              let timestamp = ClusterNodeRepository.milliseconds(now) else { throw ClusterAssignmentStateError.invalidBinding }
        try saved.inputs.requireMatching(sourceBinding)
        try store.withValidatedConnection { connection in
            try connection.transaction {
                let current = try Self.requireReplacementCleanup(saved, authority: authority, timestamp: timestamp, on: connection)
                guard current.sourceStopSHA256 == sourceBinding.nodePlanSHA256 else { throw ClusterAssignmentStateError.invalidBinding }
                var outcomes = current.outcomes
                if reservation.retainsSource {
                    try Self.insertDrainAssignment(sourceBinding, node: reservation.loss.source, operation: reservation.destinationOperation,
                                                   status: .executed, on: connection)
                    outcomes[reservation.loss.source] = Outcome(status: .executed)
                }
                try connection.run("""
                    UPDATE cluster_operation_groups SET execution_options_json = json_set(execution_options_json, '$.initialUpVersion', 2)
                    WHERE cluster_operation_uuid = ? AND json_extract(execution_options_json, '$.initialUpVersion') = 1
                    """, bindings: [Self.key(reservation.loss.previousOperation)])
                guard try connection.query("SELECT changes()") == [["1"]] else { throw ClusterAssignmentStateError.staleAssignment }
                try connection.run("""
                    UPDATE cluster_operation_groups
                    SET execution_options_json = json_set(execution_options_json, '$.initialUpVersion', 1),
                        node_outcomes_json = ?, cluster_plan_sha256 = ?
                    WHERE cluster_operation_uuid = ? AND json_extract(execution_options_json, '$.initialUpVersion') = 0
                    """, bindings: [.text(try Self.encodeOutcomes(outcomes)), .text(finalPlanSHA256), Self.key(reservation.destinationOperation)])
                guard try connection.query("SELECT changes()") == [["1"]] else { throw ClusterAssignmentStateError.staleAssignment }
                try connection.run("UPDATE cluster_superseded_stops SET state = 'completed' WHERE operation_uuid = ? AND state = 'pending'",
                                   bindings: [Self.key(reservation.destinationOperation)])
                guard try connection.query("SELECT changes()") == [["1"]] else { throw ClusterAssignmentStateError.staleAssignment }
            }
        }
    }

    private static func requireReplacementCleanup(
        _ saved: SavedReplacement, authority: ClusterWorkerRemovalAuthority, timestamp: Int64, on connection: SQLiteConnection
    ) throws -> SavedReplacement {
        let loss = saved.reservation.loss
        guard let current = try loadReplacement(project: saved.previous.projectUUID, authority: authority, on: connection),
              current.reservation == saved.reservation, current.inputs == saved.inputs, current.destinationsExecuted, current.peersVerified
        else { throw ClusterAssignmentStateError.staleAssignment }
        try ClusterWorkerRemovalRepository.requireActiveWorker(loss.source, authority: authority, presentedLeaf: .server(loss.sourceServerSHA256),
                                                               nowMilliseconds: timestamp, on: connection)
        return current
    }

    private static func validateReplacementPlacement(
        _ reservation: ReplacementReservation, inputs: ClusterAssignmentRecoveryInputs, previous: Entry, control: UUID
    ) throws {
        let old = try JSONDecoder().decode(StoredPlacementMap.self, from: Data(previous.inputs.canonicalPlacementMapJSON.utf8))
        let new = try JSONDecoder().decode(StoredPlacementMap.self, from: Data(inputs.canonicalPlacementMapJSON.utf8))
        let manifest = try ManifestValidator.validated(inputs.canonicalManifest)
        let targetNodes = reservation.destinations.map(\.node)
        let peerNodes = reservation.peers.map(\.node)
        let assigned = Set(targetNodes + peerNodes)
        let source = reservation.loss.source
        guard inputs.canonicalManifest == previous.inputs.canonicalManifest,
              old.projectUUID == previous.projectUUID, new.projectUUID == previous.projectUUID,
              !targetNodes.isEmpty, assigned.count == targetNodes.count + peerNodes.count,
              !assigned.contains(source), !peerNodes.contains(control),
              targetNodes.contains(control) == (reservation.controlManifestPath != nil),
              reservation.destinations.allSatisfy({ ($0.node == control) == ($0.serverSHA256 == nil) }),
              reservation.controlManifestPath.map({ $0 == previous.options.sourceManifestPath }) ?? true,
              Set(new.replicas.map(\.nodeUUID)) == (reservation.retainsSource ? assigned.union([source]) : assigned),
              old.replicas.count == new.replicas.count else { throw ClusterAssignmentStateError.invalidBinding }
        let byService = Dictionary(grouping: new.replicas, by: \.serviceName)
        let fixed = Set(manifest.services.filter { !$0.permitsIsolatedReplacement }.map(\.name))
        let targets = Set(targetNodes)
        var changed: Set<UUID> = []
        for original in old.replicas {
            guard let service = byService[original.serviceName], service.indices.contains(original.replicaIndex) else {
                throw ClusterAssignmentStateError.invalidBinding
            }
            let replacement = service[original.replicaIndex]
            if replacement == original { continue }
            guard original.nodeUUID == source, replacement.replicaIndex == original.replicaIndex,
                  targets.contains(replacement.nodeUUID), original.epoch < Int64.max, replacement.epoch == original.epoch + 1,
                  !fixed.contains(original.serviceName) else { throw ClusterAssignmentStateError.invalidBinding }
            changed.insert(replacement.nodeUUID)
        }
        guard changed == targets else { throw ClusterAssignmentStateError.invalidBinding }
        for (node, binding) in reservation.destinations.map({ ($0.node, $0.binding) }) + reservation.peers.map({ ($0.node, $0.binding) }) {
            let prior = previous.assignments[node]
            let generation = prior?.generation ?? 0
            guard binding.projectUUID == previous.projectUUID, binding.generation > generation,
                  targets.contains(node) || binding.generation == generation + 1,
                  binding.fencingToken != prior?.fencingToken, binding.assignmentUUID != prior?.assignmentUUID,
                  targets.contains(node) || prior != nil else { throw ClusterAssignmentStateError.invalidBinding }
            try inputs.requireMatching(binding)
        }
    }
}
