import Foundation
import HostwrightControlPlane
import HostwrightManifest

extension ClusterInitialUpJournal {
    package struct DrainOperator: Sendable {
        package let subject: String
        let generation: Int

        package init(subject: String, generation: Int) {
            self.subject = subject
            self.generation = generation
        }

        fileprivate func requireCurrent(on connection: SQLiteConnection) throws {
            try ClusterInitialUpJournal.requireCurrentOperator(subject, generation: generation, on: connection)
        }
    }

    package struct DrainReservation: Codable, Equatable, Sendable {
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

        package struct RetainedPeer: Codable, Equatable, Sendable {
            package let node: UUID
            package let binding: ClusterAssignmentBinding
            package let serverSHA256: String

            package init(node: UUID, binding: ClusterAssignmentBinding, serverSHA256: String) {
                self.node = node
                self.binding = binding
                self.serverSHA256 = serverSHA256
            }
        }

        package let confirmation: String
        package let destinationPlanSHA256: String
        package let previousOperation: UUID
        package let source: UUID
        package let sourceOperation: UUID
        package let sourceBinding: ClusterAssignmentBinding
        package let sourceServerSHA256: String
        package let destinationOperation: UUID
        package let destinations: [Destination]
        package let controlManifestPath: String?
        private let retainedPeers: [RetainedPeer]?

        package var retainsSource: Bool { sourceOperation == destinationOperation }
        package var peers: [RetainedPeer] { retainedPeers ?? [] }

        package init(
            confirmation: String, destinationPlanSHA256: String, previousOperation: UUID, source: UUID, sourceOperation: UUID, sourceBinding: ClusterAssignmentBinding,
            sourceServerSHA256: String, destinationOperation: UUID, destinations: [Destination], peers: [RetainedPeer] = [],
            controlManifestPath: String? = nil
        ) {
            self.confirmation = confirmation
            self.destinationPlanSHA256 = destinationPlanSHA256
            self.previousOperation = previousOperation
            self.source = source
            self.sourceOperation = sourceOperation
            self.sourceBinding = sourceBinding
            self.sourceServerSHA256 = sourceServerSHA256
            self.destinationOperation = destinationOperation
            self.destinations = destinations.sorted { $0.node.uuidString < $1.node.uuidString }
            self.controlManifestPath = controlManifestPath
            retainedPeers = peers.isEmpty ? nil : peers.sorted { $0.node.uuidString < $1.node.uuidString }
        }
    }

    package struct SavedDrain: Equatable, Sendable {
        package let reservation: DrainReservation
        package let confirmation: String
        package let inputs: ClusterAssignmentRecoveryInputs
        package let delegatedImageTrust: [String: ClusterDelegatedImageTrustBundle]?
        package let sourceStopped: Bool
        package let destinationsStarted: Set<UUID>
        package let peersVerified: Set<UUID>

        package func requireDestinationTrust(authority: ClusterWorkerRemovalAuthority, now: Date = Date()) throws {
            let manifest = try ManifestValidator.validated(inputs.canonicalManifest)
            guard manifest.imageTrust != nil else {
                guard delegatedImageTrust == nil else { throw ClusterDelegatedImageTrustError.bindingMismatch }
                return
            }
            let placement = try JSONDecoder().decode(StoredPlacementMap.self, from: Data(inputs.canonicalPlacementMapJSON.utf8))
            let assigned = Dictionary(grouping: placement.replicas, by: \.nodeUUID).mapValues { Set($0.map(\.serviceName)) }
            let images = Dictionary(uniqueKeysWithValues: manifest.services.compactMap { service in
                service.image.map { (service.name, $0) }
            })
            let workers = reservation.destinations.filter { $0.node != authority.controlNodeUUID }
            let delegated = delegatedImageTrust ?? [:]
            guard Set(delegated.keys) == Set(workers.map { $0.node.uuidString.lowercased() }) else {
                throw ClusterDelegatedImageTrustError.insufficientEvidence
            }
            for destination in workers {
                guard let bundle = delegated[destination.node.uuidString.lowercased()],
                      Set(bundle.records.map(\.verification.serviceName)) == assigned[destination.node] else {
                    throw ClusterDelegatedImageTrustError.insufficientEvidence
                }
                try bundle.validate()
                let scope = try ClusterWorkerImageTrustScope(assignment: .init(
                    binding: destination.binding, inputs: inputs, nodeUUID: destination.node, controlNodeUUID: authority.controlNodeUUID,
                    clusterOperationUUID: reservation.destinationOperation
                ), expectedPolicySHA256: bundle.policySHA256)
                for record in bundle.records {
                    let service = record.verification.serviceName
                    guard let image = images[service], let marker = image.lastIndex(of: "@") else {
                        throw ClusterDelegatedImageTrustError.insufficientEvidence
                    }
                    let digest = String(image[image.index(after: marker)...])
                    try scope.require(record, service: service, digest: digest, now: now)
                }
            }
        }
    }

    package func reserveDrain(
        _ reservation: DrainReservation, inputs: ClusterAssignmentRecoveryInputs, previous: Entry,
        delegatedImageTrust: [String: ClusterDelegatedImageTrustBundle]? = nil, authority: ClusterWorkerRemovalAuthority,
        operatorIdentity: DrainOperator, now: Date = Date()
    ) throws -> SavedDrain {
        let placement = try JSONDecoder().decode(StoredPlacementMap.self, from: Data(inputs.canonicalPlacementMapJSON.utf8))
        let prevPlacement = try JSONDecoder().decode(StoredPlacementMap.self, from: Data(previous.inputs.canonicalPlacementMapJSON.utf8))
        let nodes = Set(reservation.destinations.map(\.node))
        let peerNodes = Set(reservation.peers.map(\.node))
        let assignments = nodes.union(peerNodes)
        let assignedNodes = reservation.retainsSource ? assignments.union([reservation.source]) : assignments
        let sourceBinding = reservation.sourceBinding
        guard previous.operationUUID == reservation.previousOperation, previous.options.matches(authority),
              previous.outcomes.values.allSatisfy({ $0.status == .executed }),
              let sourcePredecessor = previous.assignments[reservation.source], sourcePredecessor.generation < Int64.max,
              sourceBinding.generation == sourcePredecessor.generation + 1,
              sourceBinding.projectUUID == previous.projectUUID, sourceBinding.fencingToken != sourcePredecessor.fencingToken,
              reservation.previousOperation != reservation.sourceOperation, reservation.previousOperation != reservation.destinationOperation,
              !nodes.isEmpty, nodes.count == reservation.destinations.count,
              peerNodes.count == reservation.peers.count, nodes.isDisjoint(with: peerNodes),
              !assignments.contains(reservation.source), !peerNodes.contains(authority.controlNodeUUID),
              nodes.contains(authority.controlNodeUUID) == (reservation.controlManifestPath != nil),
              reservation.destinations.allSatisfy({ ($0.node == authority.controlNodeUUID) == ($0.serverSHA256 == nil) }),
              reservation.controlManifestPath.map({ $0 == previous.options.sourceManifestPath }) ?? true,
              placement.projectUUID == previous.projectUUID, Set(placement.replicas.map(\.nodeUUID)) == assignedNodes,
              reservation.confirmation.wholeMatch(of: /[0-9a-f]{64}/) != nil,
              reservation.destinationPlanSHA256.wholeMatch(of: /[0-9a-f]{64}/) != nil,
              inputs.manifestSHA256 == previous.inputs.manifestSHA256,
              let timestamp = ClusterNodeRepository.milliseconds(now) else { throw ClusterAssignmentStateError.invalidBinding }
        try inputs.requireMatching(sourceBinding)
        let proposed = SavedDrain(reservation: reservation, confirmation: reservation.confirmation, inputs: inputs,
                                  delegatedImageTrust: delegatedImageTrust, sourceStopped: false, destinationsStarted: [], peersVerified: [])
        try proposed.requireDestinationTrust(authority: authority, now: now)
        let options = Options(authority: authority, subject: previous.options.subject, timeoutSeconds: previous.options.timeoutSeconds,
                              parallelism: previous.options.parallelism, delegatedImageTrust: delegatedImageTrust,
                              controlManifestPath: reservation.controlManifestPath, sourceManifestPath: previous.options.sourceManifestPath)
        for destination in reservation.destinations {
            let prior = previous.assignments[destination.node]
            let generation = prior?.generation ?? 0
            guard destination.binding.generation > generation,
                  destination.binding.projectUUID == previous.projectUUID,
                  destination.binding.fencingToken != prior?.fencingToken else {
                throw ClusterAssignmentStateError.invalidBinding
            }
            try inputs.requireMatching(destination.binding)
        }
        let previousByNode = Dictionary(grouping: prevPlacement.replicas, by: \.nodeUUID)
        let resultingByNode = Dictionary(grouping: placement.replicas, by: \.nodeUUID)
        for peer in reservation.peers {
            guard let prior = previous.assignments[peer.node], prior.generation < Int64.max,
                  peer.binding.projectUUID == previous.projectUUID, peer.binding.generation == prior.generation + 1,
                  peer.binding.assignmentUUID != prior.assignmentUUID, peer.binding.fencingToken != prior.fencingToken,
                  let placed = previousByNode[peer.node], placed == resultingByNode[peer.node] else {
                throw ClusterAssignmentStateError.invalidBinding
            }
            try inputs.requireMatching(peer.binding)
        }
        return try store.withValidatedConnection { connection in
            try connection.transaction {
                try Self.requireAuthority(authority, on: connection)
                try operatorIdentity.requireCurrent(on: connection)
                if let saved = try Self.drain(confirmation: reservation.confirmation, project: previous.projectUUID, authority: authority, on: connection) {
                    guard saved.reservation == reservation, saved.inputs == inputs, saved.delegatedImageTrust == delegatedImageTrust else {
                        throw ClusterAssignmentStateError.conflictingReplay
                    }
                    return saved
                }
                guard try Self.load(project: previous.projectUUID, on: connection) == previous,
                      try !Self.hasTeardown(project: previous.projectUUID, on: connection),
                      try !Self.hasUnsettledDisruptions(project: previous.projectUUID, on: connection) else {
                    throw ClusterAssignmentStateError.staleAssignment
                }
                try Self.requireDrainSource(reservation, authority: authority, timestamp: timestamp, on: connection)
                try ClusterNodeRepository.requirePlacementPins(
                    Dictionary(uniqueKeysWithValues: reservation.destinations.map { ($0.node, $0.pin) }),
                    controlNode: authority.controlNodeUUID, on: connection
                )
                for destination in reservation.destinations {
                    guard try Self.nextAssignmentGeneration(project: previous.projectUUID, node: destination.node, on: connection)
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
                let outcomes = Self.drainOutcomes(reservation, stopped: false, started: [], verified: [])
                try connection.run("""
                    INSERT INTO cluster_operation_groups (
                        cluster_operation_uuid, project_uuid, cluster_plan_sha256, direction, lifecycle_command,
                        canonical_manifest, placement_map_json, execution_options_json, node_outcomes_json
                    ) VALUES (?, ?, ?, 'start', 'up', ?, ?, json_set(?, '$.initialUpVersion', 0), ?)
                    """, bindings: [
                        Self.key(reservation.destinationOperation), Self.key(previous.projectUUID), .text(reservation.destinationPlanSHA256),
                        .text(inputs.canonicalManifest), .text(inputs.canonicalPlacementMapJSON), .text(try Self.encode(options)),
                        .text(try Self.encodeOutcomes(outcomes))
                    ])
                for destination in reservation.destinations {
                    try Self.insertDrainAssignment(destination.binding, node: destination.node, operation: reservation.destinationOperation,
                                                   status: .pending, on: connection)
                }
                try connection.run("""
                    INSERT INTO cluster_superseded_stops (
                        operation_uuid, source_node_uuid, project_uuid, assignment_uuid, generation, fencing_token,
                        manifest_sha256, placement_map_sha256, reservation_json, stop_plan_sha256, state
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'pending')
                    """, bindings: [
                        Self.key(reservation.destinationOperation), Self.key(reservation.source), Self.key(previous.projectUUID),
                        Self.key(sourceBinding.assignmentUUID), .int64(sourceBinding.generation), Self.key(sourceBinding.fencingToken),
                        .text(sourceBinding.manifestSHA256), .text(sourceBinding.placementMapSHA256),
                        .text(try Self.encode(reservation)), .text(sourceBinding.nodePlanSHA256)
                    ])
                return proposed
            }
        }
    }

    package func loadDrain(project: UUID, confirmation: String, authority: ClusterWorkerRemovalAuthority) throws -> SavedDrain? {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try Self.requireAuthority(authority, on: connection)
                return try Self.drain(confirmation: confirmation, project: project, authority: authority, on: connection)
            }
        }
    }

    package func recordDrainSourceStop(
        _ saved: SavedDrain, operation: UUID, planSHA256: String,
        serverSHA256: String, authority: ClusterWorkerRemovalAuthority, operatorIdentity: DrainOperator,
        now: Date = Date(), latencyMilliseconds: UInt64? = nil
    ) throws {
        let reservation = saved.reservation
        guard operation == reservation.sourceOperation, planSHA256 == reservation.sourceBinding.nodePlanSHA256,
              serverSHA256 == reservation.sourceServerSHA256, let timestamp = ClusterNodeRepository.milliseconds(now) else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        try store.withValidatedConnection { connection in
            try connection.transaction {
                try operatorIdentity.requireCurrent(on: connection)
                guard let current = try Self.drain(confirmation: saved.confirmation, project: reservation.sourceBinding.projectUUID, authority: authority, on: connection),
                      current.reservation == reservation, current.inputs == saved.inputs else {
                    throw ClusterAssignmentStateError.staleAssignment
                }
                try Self.requireDrainSource(reservation, authority: authority, timestamp: timestamp, on: connection)
                if current.sourceStopped { return }
                guard let prior = try Self.load(project: reservation.sourceBinding.projectUUID, on: connection),
                      prior.operationUUID == reservation.previousOperation, prior.options.matches(authority),
                      try !Self.hasTeardown(project: prior.projectUUID, on: connection) else {
                    throw ClusterAssignmentStateError.staleAssignment
                }
                try connection.run("""
                    UPDATE cluster_superseded_stops SET state = 'completed'
                    WHERE operation_uuid = ? AND state = 'pending'
                    """, bindings: [Self.key(reservation.destinationOperation)])
                guard try connection.query("SELECT changes()") == [["1"]] else { throw ClusterAssignmentStateError.staleAssignment }
                try EventLedger.insertAssignmentCompletion(operation: operation, node: reservation.source, timestamp: now,
                    latencyMilliseconds: latencyMilliseconds, on: connection)
                if reservation.retainsSource {
                    try Self.insertDrainAssignment(reservation.sourceBinding, node: reservation.source,
                                                   operation: operation, status: .executed, on: connection)
                    let outcomes = Self.drainOutcomes(reservation, stopped: true, started: [], verified: [])
                    try connection.run("UPDATE cluster_operation_groups SET node_outcomes_json = ? WHERE cluster_operation_uuid = ?",
                                       bindings: [.text(try Self.encodeOutcomes(outcomes)), Self.key(operation)])
                }
            }
        }
    }

    package func recordDrainRetainedPeer(
        _ saved: SavedDrain, node: UUID, operation: UUID, planSHA256: String,
        serverSHA256: String, authority: ClusterWorkerRemovalAuthority, operatorIdentity: DrainOperator,
        now: Date = Date(), latencyMilliseconds: UInt64? = nil
    ) throws {
        let reservation = saved.reservation
        let project = reservation.sourceBinding.projectUUID
        guard operation == reservation.destinationOperation, let timestamp = ClusterNodeRepository.milliseconds(now),
              let peer = reservation.peers.first(where: { $0.node == node }),
              peer.binding.nodePlanSHA256 == planSHA256, peer.serverSHA256 == serverSHA256 else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        try store.withValidatedConnection { connection in
            try connection.transaction {
                try operatorIdentity.requireCurrent(on: connection)
                try ClusterWorkerRemovalRepository.requireActiveWorker(node, authority: authority, presentedLeaf: .server(serverSHA256),
                                                                        nowMilliseconds: timestamp, on: connection)
                guard let current = try Self.drain(confirmation: saved.confirmation, project: project, authority: authority, on: connection),
                      current.reservation == reservation, current.inputs == saved.inputs, current.sourceStopped else {
                    throw ClusterAssignmentStateError.staleAssignment
                }
                if current.peersVerified.contains(node) { return }
                guard try Self.load(project: project, on: connection)?.operationUUID == reservation.previousOperation,
                      try !Self.hasTeardown(project: project, on: connection) else { throw ClusterAssignmentStateError.staleAssignment }
                try EventLedger.insertAssignmentCompletion(operation: operation, node: node, timestamp: now,
                    latencyMilliseconds: latencyMilliseconds, on: connection)
                let outcomes = Self.drainOutcomes(reservation, stopped: true, started: current.destinationsStarted,
                                                  verified: current.peersVerified.union([node]))
                try connection.run("UPDATE cluster_operation_groups SET node_outcomes_json = ? WHERE cluster_operation_uuid = ?",
                                   bindings: [.text(try Self.encodeOutcomes(outcomes)), Self.key(operation)])
            }
        }
    }

    package func recordDrainDestination(
        _ saved: SavedDrain, node: UUID, operation: UUID, planSHA256: String,
        serverSHA256: String?, authority: ClusterWorkerRemovalAuthority, operatorIdentity: DrainOperator,
        now: Date = Date(), latencyMilliseconds: UInt64? = nil
    ) throws {
        let reservation = saved.reservation
        guard operation == reservation.destinationOperation, let timestamp = ClusterNodeRepository.milliseconds(now),
              let target = reservation.destinations.first(where: { $0.node == node }),
              target.binding.nodePlanSHA256 == planSHA256, target.serverSHA256 == serverSHA256,
              (node == authority.controlNodeUUID) == (serverSHA256 == nil) else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        let project = reservation.sourceBinding.projectUUID
        try store.withValidatedConnection { connection in
            try connection.transaction {
                try operatorIdentity.requireCurrent(on: connection)
                try Self.requireAuthority(authority, on: connection)
                if let serverSHA256 {
                    try ClusterWorkerRemovalRepository.requireActiveWorker(node, authority: authority,
                        presentedLeaf: .server(serverSHA256), nowMilliseconds: timestamp, on: connection)
                }
                guard let current = try Self.drain(confirmation: saved.confirmation, project: project, authority: authority, on: connection),
                      current.reservation == reservation, current.inputs == saved.inputs, current.sourceStopped,
                      current.peersVerified.count == reservation.peers.count else {
                    throw ClusterAssignmentStateError.staleAssignment
                }
                if current.destinationsStarted.contains(node) { return }
                guard let prior = try Self.load(project: project, on: connection), prior.operationUUID == reservation.previousOperation,
                      prior.options.matches(authority), try !Self.hasTeardown(project: project, on: connection),
                      try connection.query("SELECT cordoned FROM cluster_nodes WHERE node_uuid = ?",
                                           bindings: [Self.key(node)]) == [["0"]] else {
                    throw ClusterAssignmentStateError.staleAssignment
                }
                try connection.run("""
                    UPDATE cluster_assignments SET state = 'executed'
                    WHERE cluster_operation_uuid = ? AND node_uuid = ? AND assignment_uuid = ? AND state = 'pending'
                    """, bindings: [Self.key(operation), Self.key(node), Self.key(target.binding.assignmentUUID)])
                guard try connection.query("SELECT changes()") == [["1"]] else { throw ClusterAssignmentStateError.staleAssignment }
                try EventLedger.insertAssignmentCompletion(operation: operation, node: node, timestamp: now,
                    latencyMilliseconds: latencyMilliseconds, on: connection)
                let started = current.destinationsStarted.union([node])
                let outcomes = Self.drainOutcomes(reservation, stopped: true, started: started, verified: current.peersVerified)
                try connection.run("UPDATE cluster_operation_groups SET node_outcomes_json = ? WHERE cluster_operation_uuid = ?",
                                   bindings: [.text(try Self.encodeOutcomes(outcomes)), Self.key(operation)])
                if started.count == reservation.destinations.count {
                    for peer in reservation.peers {
                        try Self.insertDrainAssignment(peer.binding, node: peer.node, operation: operation, status: .executed, on: connection)
                    }
                    try connection.run("""
                        UPDATE cluster_operation_groups
                        SET execution_options_json = json_set(execution_options_json, '$.initialUpVersion', 2)
                        WHERE cluster_operation_uuid = ?
                        """, bindings: [Self.key(reservation.previousOperation)])
                    try connection.run("""
                        UPDATE cluster_operation_groups
                        SET execution_options_json = json_set(execution_options_json, '$.initialUpVersion', 1)
                        WHERE cluster_operation_uuid = ?
                        """, bindings: [Self.key(operation)])
                }
            }
        }
    }

    private static func drainOutcomes(_ reservation: DrainReservation, stopped: Bool, started: Set<UUID>, verified: Set<UUID>) -> [UUID: Outcome] {
        var outcomes = Dictionary(uniqueKeysWithValues: reservation.destinations.map {
            ($0.node, Outcome(status: started.contains($0.node) ? .executed : .pending))
        })
        for peer in reservation.peers { outcomes[peer.node] = Outcome(status: verified.contains(peer.node) ? .executed : .pending) }
        if reservation.retainsSource, stopped { outcomes[reservation.source] = Outcome(status: .executed) }
        return outcomes
    }

    static func insertDrainAssignment(
        _ binding: ClusterAssignmentBinding, node: UUID, operation: UUID, status: Outcome.Status, on connection: SQLiteConnection
    ) throws {
        try connection.run("""
            INSERT INTO cluster_assignments (
                assignment_uuid, cluster_operation_uuid, project_uuid, node_uuid, generation, fencing_token,
                slice_sha256, manifest_sha256, node_plan_sha256, state
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, bindings: [key(binding.assignmentUUID), key(operation), key(binding.projectUUID), key(node),
                             .int64(binding.generation), key(binding.fencingToken), .text(binding.placementMapSHA256),
                             .text(binding.manifestSHA256), .text(binding.nodePlanSHA256), .text(status.rawValue)])
    }

    private static func requireDrainSource(
        _ reservation: DrainReservation, authority: ClusterWorkerRemovalAuthority, timestamp: Int64, on connection: SQLiteConnection
    ) throws {
        try ClusterWorkerRemovalRepository.requireActiveWorker(reservation.source, authority: authority,
            presentedLeaf: .server(reservation.sourceServerSHA256), nowMilliseconds: timestamp, on: connection)
        guard try connection.query("SELECT cordoned FROM cluster_nodes WHERE node_uuid = ?", bindings: [key(reservation.source)]) == [["1"]] else {
            throw ClusterAssignmentStateError.staleAssignment
        }
    }

    static func drain(
        confirmation: String, project: UUID, authority: ClusterWorkerRemovalAuthority, on connection: SQLiteConnection
    ) throws -> SavedDrain? {
        let rows = try connection.query("""
            SELECT stop.reservation_json, stop.state, run.canonical_manifest, run.placement_map_json,
                   run.node_outcomes_json, run.cluster_operation_uuid, stop.source_node_uuid, stop.assignment_uuid,
                   stop.generation, stop.fencing_token, stop.stop_plan_sha256, run.cluster_plan_sha256, run.execution_options_json
            FROM cluster_superseded_stops AS stop
            JOIN cluster_operation_groups AS run ON run.cluster_operation_uuid = stop.operation_uuid
            WHERE stop.project_uuid = ? AND run.project_uuid = stop.project_uuid AND stop.state != 'cancelled'
              AND json_extract(stop.reservation_json, '$.confirmation') = ?
              AND run.direction = 'start' AND run.lifecycle_command = 'up'
              AND lower(json_extract(run.execution_options_json, '$.clusterUUID')) = ?
              AND json_extract(run.execution_options_json, '$.authoritySHA256') = ?
              AND json_extract(run.execution_options_json, '$.certificateGeneration') = ?
              AND json_extract(run.execution_options_json, '$.membershipEpoch') = ?
            """, bindings: [key(project), .text(confirmation), key(authority.clusterUUID), .text(authority.authoritySHA256),
                               .int64(authority.authorityGeneration), .int64(authority.membershipEpoch)])
        guard let row = rows.first else { return nil }
        guard rows.count == 1, let document = row[0], let phase = row[1], let manifest = row[2], let placement = row[3],
              let outcomesJSON = row[4], let optionsJSON = row[12] else { throw ClusterAssignmentStateError.invalidBinding }
        let reservation = try JSONDecoder().decode(DrainReservation.self, from: Data(document.utf8))
        let binding = reservation.sourceBinding
        guard reservation.destinationOperation.uuidString.lowercased() == row[5], reservation.source.uuidString.lowercased() == row[6],
              binding.assignmentUUID.uuidString.lowercased() == row[7], String(binding.generation) == row[8],
              binding.fencingToken.uuidString.lowercased() == row[9], binding.nodePlanSHA256 == row[10],
              binding.projectUUID == project, reservation.destinationPlanSHA256 == row[11],
              reservation.confirmation == confirmation else { throw ClusterAssignmentStateError.invalidBinding }
        let inputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: manifest, canonicalPlacementMapJSON: placement)
        try inputs.requireMatching(binding)
        let options = try JSONDecoder().decode(Options.self, from: Data(optionsJSON.utf8))
        guard options.controlManifestPath == reservation.controlManifestPath else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        let outcomes = try JSONDecoder().decode([String: Outcome].self, from: Data(outcomesJSON.utf8))
        var nodes = Set(reservation.destinations.map { $0.node.uuidString.lowercased() } + reservation.peers.map { $0.node.uuidString.lowercased() })
        if reservation.retainsSource, phase == "completed" {
            let source = reservation.source.uuidString.lowercased()
            nodes.insert(source)
            guard outcomes[source]?.status == .executed,
                  try connection.query("""
                      SELECT 1 FROM cluster_assignments
                      WHERE cluster_operation_uuid = ? AND project_uuid = ? AND node_uuid = ? AND assignment_uuid = ?
                          AND generation = ? AND fencing_token = ? AND slice_sha256 = ? AND manifest_sha256 = ?
                          AND node_plan_sha256 = ? AND state = 'executed'
                      """, bindings: [key(reservation.destinationOperation), key(project), key(reservation.source), key(binding.assignmentUUID),
                                       .int64(binding.generation), key(binding.fencingToken), .text(binding.placementMapSHA256),
                                       .text(binding.manifestSHA256), .text(binding.nodePlanSHA256)]) == [["1"]] else {
                throw ClusterAssignmentStateError.staleAssignment
            }
        }
        guard Set(outcomes.keys) == nodes, outcomes.values.allSatisfy({ $0.status == .pending || $0.status == .executed }) else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        let started = Set(reservation.destinations.filter { outcomes[$0.node.uuidString.lowercased()]?.status == .executed }.map(\.node))
        let verified = Set(reservation.peers.filter { outcomes[$0.node.uuidString.lowercased()]?.status == .executed }.map(\.node))
        guard (phase == "completed" || verified.isEmpty), (started.isEmpty || verified.count == reservation.peers.count) else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        return SavedDrain(reservation: reservation, confirmation: confirmation, inputs: inputs,
                          delegatedImageTrust: options.delegatedImageTrust, sourceStopped: phase == "completed",
                          destinationsStarted: started, peersVerified: verified)
    }
}
