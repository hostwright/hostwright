import Foundation
import HostwrightRuntime

public struct ClusterDependencyTarget: Codable, Equatable, Hashable, Sendable {
    public let projectUUID: UUID
    public let nodeUUID: UUID
    public let placementID: UUID
    public let placementEpoch: Int64
    public let assignmentGeneration: Int64

    public init(projectUUID: UUID, nodeUUID: UUID, placementID: UUID, placementEpoch: Int64, assignmentGeneration: Int64) throws {
        guard placementEpoch > 0, assignmentGeneration > 0 else { throw ClusterDependencyFactError.invalidFact }
        self.projectUUID = projectUUID
        self.nodeUUID = nodeUUID
        self.placementID = placementID
        self.placementEpoch = placementEpoch
        self.assignmentGeneration = assignmentGeneration
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            projectUUID: fields.decode(UUID.self, forKey: .projectUUID), nodeUUID: fields.decode(UUID.self, forKey: .nodeUUID),
            placementID: fields.decode(UUID.self, forKey: .placementID), placementEpoch: fields.decode(Int64.self, forKey: .placementEpoch),
            assignmentGeneration: fields.decode(Int64.self, forKey: .assignmentGeneration)
        )
    }
}

public enum ClusterDependencyState: String, Codable, Equatable, Sendable {
    case unavailable, started, ready, completed, stopped, removed

    fileprivate var canVerifyRestart: Bool { [.started, .ready, .completed].contains(self) }

    public func satisfies(_ condition: RuntimeDependencyCondition) -> Bool {
        switch condition {
        case .started: self == .started || self == .ready
        case .ready: self == .ready
        case .completed: self == .completed
        }
    }
}

public struct ClusterDependencyFact: Codable, Equatable, Sendable {
    public let clusterOperationUUID: UUID
    public let target: ClusterDependencyTarget
    public let sequence: Int64
    public let state: ClusterDependencyState
    public let observedAtMilliseconds: Int64
    public let resourceUUID: UUID?
    public let restartVerified: Bool?

    package init(
        clusterOperationUUID: UUID, target: ClusterDependencyTarget, sequence: Int64, state: ClusterDependencyState,
        observedAtMilliseconds: Int64, resourceUUID: UUID?, restartVerified: Bool?
    ) {
        self.clusterOperationUUID = clusterOperationUUID
        self.target = target
        self.sequence = sequence
        self.state = state
        self.observedAtMilliseconds = observedAtMilliseconds
        self.resourceUUID = resourceUUID
        self.restartVerified = restartVerified
    }

    package func requireValid() throws {
        guard sequence > 0, observedAtMilliseconds >= 0, target.placementEpoch > 0, target.assignmentGeneration > 0,
              state == .unavailable || resourceUUID != nil,
              restartVerified != true || state.canVerifyRestart else {
            throw ClusterDependencyFactError.invalidFact
        }
    }
}

public enum ClusterDependencyFactError: Error, Equatable, Sendable, StateTransactionPreservedError {
    case invalidFact, unauthorizedSource, staleObservation, conflictingReplay, sequenceExhausted
}

package struct ClusterDependencyFactRepository: Sendable {
    package static let maximumReadyAgeMilliseconds: Int64 = 15_000
    package static let maximumClockLeadMilliseconds: Int64 = 2_000
    private let store: SQLiteStateStore

    package init(store: SQLiteStateStore) {
        self.store = store
    }

    package func recordLocal(
        target: ClusterDependencyTarget, state: ClusterDependencyState, resourceUUID: UUID?,
        assignment: ClusterAcceptedAssignment, observedAt: Date, now: Date,
        authority: ClusterWorkerAssignmentAuthority
    ) throws -> ClusterDependencyFact {
        try recordLocal(target: target, state: state, resourceUUID: resourceUUID, assignment: assignment, observedAt: observedAt, now: now) {
            try authority.require(on: $0)
            try assignment.requireCurrent(on: $0)
        }
    }

    package func recordControlUp(
        target: ClusterDependencyTarget, state: ClusterDependencyState, resourceUUID: UUID?,
        assignment: ClusterAcceptedAssignment, observedAt: Date, now: Date, authority: ClusterWorkerRemovalAuthority,
        forRolloutBudget: Bool = false
    ) throws -> ClusterDependencyFact {
        guard assignment.nodeUUID == authority.controlNodeUUID, assignment.controlNodeUUID == authority.controlNodeUUID,
              [.unavailable, .started, .ready, .completed].contains(state) else { throw ClusterDependencyFactError.unauthorizedSource }
        return try recordLocal(target: target, state: state, resourceUUID: resourceUUID, assignment: assignment, observedAt: observedAt, now: now) {
            guard try ClusterInitialUpJournal.requireControlAssignment(assignment.binding, operation: assignment.clusterOperationUUID,
                authority: authority, manifestPath: nil, forRolloutBudget: forRolloutBudget,
                observing: target.placementID, on: $0) == assignment else {
                throw ClusterAssignmentStateError.staleAssignment
            }
        }
    }

    package func recordControlDown(
        target: ClusterDependencyTarget, state: ClusterDependencyState, resourceUUID: UUID?, assignment: ClusterAcceptedAssignment,
        predecessor: ClusterAssignmentBinding, previousOperation: UUID, schedule: ClusterDownReplicaSchedule,
        observedAt: Date, now: Date, authority: ClusterWorkerRemovalAuthority, kind: ClusterInitialUpJournal.TeardownKind = .down
    ) throws -> ClusterDependencyFact {
        guard assignment.nodeUUID == authority.controlNodeUUID, assignment.controlNodeUUID == authority.controlNodeUUID,
              state == .stopped || state == .unavailable else { throw ClusterDependencyFactError.unauthorizedSource }
        return try recordLocal(target: target, state: state, resourceUUID: resourceUUID, assignment: assignment, observedAt: observedAt, now: now) {
            guard try ClusterInitialUpJournal.requireControlTeardownSource(assignment.binding, operation: assignment.clusterOperationUUID,
                predecessor: predecessor, previousOperation: previousOperation, placements: [target.placementID], schedule: schedule,
                authority: authority, kind: kind, on: $0) == assignment else { throw ClusterAssignmentStateError.staleAssignment }
        }
    }

    package func recordControlStart(
        target: ClusterDependencyTarget, state: ClusterDependencyState, resourceUUID: UUID?, assignment: ClusterAcceptedAssignment,
        plan: ClusterInitialUpJournal.RetainedStartPlan, schedule: ClusterDownReplicaSchedule,
        observedAt: Date, now: Date, authority: ClusterWorkerRemovalAuthority
    ) throws -> ClusterDependencyFact {
        guard [.unavailable, .started, .ready, .completed].contains(state) else { throw ClusterDependencyFactError.unauthorizedSource }
        return try recordLocal(target: target, state: state, resourceUUID: resourceUUID, assignment: assignment, observedAt: observedAt, now: now) {
            guard try ClusterInitialUpJournal.requireControlStart(plan, binding: assignment.binding,
                schedule: schedule, authority: authority, on: $0) == assignment else { throw ClusterAssignmentStateError.staleAssignment }
        }
    }

    package func recordControlRemoval(
        target: ClusterDependencyTarget, state: ClusterDependencyState, resourceUUID: UUID?, assignment: ClusterAcceptedAssignment,
        plan: ClusterInitialUpJournal.RemovalPlan, schedule: ClusterDownReplicaSchedule,
        observedAt: Date, now: Date, authority: ClusterWorkerRemovalAuthority
    ) throws -> ClusterDependencyFact {
        guard state == .removed || state == .unavailable else { throw ClusterDependencyFactError.unauthorizedSource }
        return try recordLocal(target: target, state: state, resourceUUID: resourceUUID, assignment: assignment, observedAt: observedAt, now: now) {
            guard try ClusterInitialUpJournal.requireControlRemoval(plan, binding: assignment.binding,
                schedule: schedule, authority: authority, on: $0) == assignment else { throw ClusterAssignmentStateError.staleAssignment }
        }
    }

    private func recordLocal(
        target: ClusterDependencyTarget, state: ClusterDependencyState, resourceUUID: UUID?,
        assignment: ClusterAcceptedAssignment, observedAt: Date, now: Date, authorize: (SQLiteConnection) throws -> Void
    ) throws -> ClusterDependencyFact {
        let binding = assignment.binding
        let placements = try JSONDecoder().decode(
            StoredPlacementMap.self, from: Data(assignment.inputs.canonicalPlacementMapJSON.utf8)
        )
        guard target.projectUUID == binding.projectUUID, target.projectUUID == placements.projectUUID,
              target.nodeUUID == assignment.nodeUUID, target.assignmentGeneration == binding.generation,
              placements.replicas.contains(where: { replica in
                  replica.nodeUUID == target.nodeUUID && replica.epoch == target.placementEpoch &&
                      ClusterOwnershipPlacement.identifier(
                          projectUUID: binding.projectUUID, service: replica.serviceName, replicaIndex: replica.replicaIndex,
                          nodeUUID: replica.nodeUUID, epoch: replica.epoch
                      ) == target.placementID.uuidString.lowercased()
              }) else { throw ClusterDependencyFactError.unauthorizedSource }
        let observed = try Self.milliseconds(observedAt)
        let received = try Self.milliseconds(now)
        guard observed <= received, observed >= received - Self.maximumReadyAgeMilliseconds else {
            throw ClusterDependencyFactError.staleObservation
        }
        let sequenceKey: [SQLiteValue] = [
            .text(binding.projectUUID.uuidString.lowercased()), .text(target.placementID.uuidString.lowercased())
        ]
        return try store.withValidatedConnection { connection in
            try connection.transaction {
                try authorize(connection)
                let sequences = try connection.query(
                    "SELECT last_sequence FROM cluster_dependency_sequences WHERE project_uuid = ? AND placement_id = ?",
                    bindings: sequenceKey
                )
                let prior = sequences.first?.first.flatMap { $0 }.flatMap(Int64.init) ?? 0
                guard prior < Int64.max else { throw ClusterDependencyFactError.sequenceExhausted }
                let fact = ClusterDependencyFact(
                    clusterOperationUUID: assignment.clusterOperationUUID, target: target, sequence: prior + 1,
                    state: state, observedAtMilliseconds: observed, resourceUUID: resourceUUID, restartVerified: nil
                )
                try fact.requireValid()
                try receive(fact, receivedAt: received, on: connection)
                try connection.run(
                    """
                    INSERT INTO cluster_dependency_sequences (project_uuid, placement_id, last_sequence) VALUES (?, ?, ?)
                    ON CONFLICT(project_uuid, placement_id) DO UPDATE SET last_sequence = excluded.last_sequence
                    """,
                    bindings: sequenceKey + [.int64(fact.sequence)]
                )
                return fact
            }
        }
    }

    package func receiveFromControl(
        _ facts: [ClusterDependencyFact], scope: ClusterDependencyFactScope, now: Date,
        authority: ClusterWorkerAssignmentAuthority? = nil
    ) throws {
        guard facts.count <= 4_096, Set(facts.map(\.target)).count == facts.count else {
            throw ClusterDependencyFactError.invalidFact
        }
        let operation = scope.assignment.clusterOperationUUID
        guard facts.allSatisfy({ $0.clusterOperationUUID == operation && scope.targets.contains($0.target) }) else {
            throw ClusterDependencyFactError.unauthorizedSource
        }
        let receivedAt = try Self.milliseconds(now)
        for fact in facts {
            try fact.requireValid()
            guard fact.observedAtMilliseconds - receivedAt <= Self.maximumClockLeadMilliseconds else {
                throw ClusterDependencyFactError.invalidFact
            }
        }
        try store.withValidatedConnection { connection in
            try connection.transaction {
                try authority?.require(on: connection)
                try scope.assignment.requireCurrent(on: connection)
                for fact in facts {
                    do { try receive(fact, receivedAt: receivedAt, on: connection) }
                    catch ClusterDependencyFactError.staleObservation { continue }
                }
            }
        }
    }

    package func freshFact(
        target: ClusterDependencyTarget, scope: ClusterDependencyFactScope, now: Date
    ) throws -> ClusterDependencyFact? {
        guard scope.targets.contains(target) else { throw ClusterDependencyFactError.unauthorizedSource }
        let current = try Self.milliseconds(now)
        let operation = scope.assignment.clusterOperationUUID
        return try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try scope.assignment.requireCurrent(on: connection)
                guard let observation = try load(target: target, operation: operation, on: connection),
                      observation.receivedAt <= current,
                      observation.receivedAt >= current - Self.maximumReadyAgeMilliseconds,
                      observation.fact.observedAtMilliseconds >= current - Self.maximumReadyAgeMilliseconds,
                      observation.fact.observedAtMilliseconds - observation.receivedAt <= Self.maximumClockLeadMilliseconds else {
                    return nil
                }
                return observation.fact
            }
        }
    }

    private func receive(_ fact: ClusterDependencyFact, receivedAt: Int64, on connection: SQLiteConnection) throws {
        let operation = fact.clusterOperationUUID
        let target = fact.target
        let resource = fact.resourceUUID?.uuidString.lowercased()
        let restart = fact.restartVerified == true
        if let prior = try load(target: target, operation: operation, on: connection)?.fact {
            guard fact.sequence >= prior.sequence else { throw ClusterDependencyFactError.staleObservation }
            if fact.sequence == prior.sequence {
                guard fact.state == prior.state, fact.observedAtMilliseconds == prior.observedAtMilliseconds,
                      fact.resourceUUID == prior.resourceUUID, restart == (prior.restartVerified == true) else {
                    throw ClusterDependencyFactError.conflictingReplay
                }
                return
            }
            guard fact.observedAtMilliseconds >= prior.observedAtMilliseconds else {
                throw ClusterDependencyFactError.staleObservation
            }
        }
        try connection.run(
            """
            INSERT INTO cluster_dependency_facts (
                cluster_operation_uuid, project_uuid, node_uuid, placement_id, placement_epoch, assignment_generation,
                observation_sequence, state, observed_at_ms, received_at_ms, resource_uuid, restart_verified
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(cluster_operation_uuid, project_uuid, node_uuid, placement_id, placement_epoch, assignment_generation)
            DO UPDATE SET observation_sequence = excluded.observation_sequence, state = excluded.state,
                observed_at_ms = excluded.observed_at_ms, received_at_ms = excluded.received_at_ms,
                resource_uuid = excluded.resource_uuid, restart_verified = excluded.restart_verified
            WHERE excluded.observation_sequence > cluster_dependency_facts.observation_sequence
                AND excluded.observed_at_ms >= cluster_dependency_facts.observed_at_ms
            """,
            bindings: key(target: target, operation: operation) + [
                .int64(fact.sequence), .text(fact.state.rawValue), .int64(fact.observedAtMilliseconds), .int64(receivedAt),
                resource.map(SQLiteValue.text) ?? .null, .bool(restart)
            ]
        )
        guard try connection.query("SELECT changes()") == [["1"]] else {
            throw ClusterDependencyFactError.staleObservation
        }
    }

    func load(
        target: ClusterDependencyTarget, operation: UUID, on connection: SQLiteConnection
    ) throws -> (fact: ClusterDependencyFact, receivedAt: Int64)? {
        let row = try connection.query(
            """
            SELECT observation_sequence, state, observed_at_ms, received_at_ms, resource_uuid, restart_verified FROM cluster_dependency_facts
            WHERE cluster_operation_uuid = ? AND project_uuid = ? AND node_uuid = ? AND placement_id = ?
                AND placement_epoch = ? AND assignment_generation = ?
            """,
            bindings: key(target: target, operation: operation)
        ).first
        guard let row else { return nil }
        guard row.count == 6, let sequence = row[0].flatMap(Int64.init),
              let state = row[1].flatMap(ClusterDependencyState.init(rawValue:)), let observedAt = row[2].flatMap(Int64.init),
              let receivedAt = row[3].flatMap(Int64.init), receivedAt >= 0 else { throw ClusterDependencyFactError.invalidFact }
        let fact = ClusterDependencyFact(
            clusterOperationUUID: operation, target: target, sequence: sequence, state: state,
            observedAtMilliseconds: observedAt, resourceUUID: row[4].flatMap(UUID.init(uuidString:)), restartVerified: row[5] == "1" ? true : nil
        )
        try fact.requireValid()
        return (fact, receivedAt)
    }

    private func key(target: ClusterDependencyTarget, operation: UUID) -> [SQLiteValue] {
        [
            .text(operation.uuidString.lowercased()), .text(target.projectUUID.uuidString.lowercased()),
            .text(target.nodeUUID.uuidString.lowercased()), .text(target.placementID.uuidString.lowercased()),
            .int64(target.placementEpoch), .int64(target.assignmentGeneration)
        ]
    }

    private static func milliseconds(_ date: Date) throws -> Int64 {
        guard let milliseconds = Int64(exactly: (date.timeIntervalSince1970 * 1_000).rounded(.down)), milliseconds >= 0 else {
            throw ClusterDependencyFactError.invalidFact
        }
        return milliseconds
    }
}
