import Foundation
import HostwrightControlPlane
import HostwrightCore
import HostwrightManifest

package enum ClusterDisruptionPermitError: Error, Equatable, StateTransactionPreservedError {
    case invalidScope, stalePermit, invalidObservation, budgetExhausted, completionUnverified, unresolvedPredecessor
}

package struct ClusterDisruptionPermit: Codable, Equatable, Sendable {
    package let id: UUID
    package let operationUUID: UUID
    package let target: ClusterDependencyTarget
    package let assignment: ClusterAssignmentBinding
}

package struct ClusterDisruptionDispatch: Codable, Equatable, Sendable {
    package let permit: ClusterDisruptionPermit
    package let authorizedAtMilliseconds: Int64
    package let previousObservationSequence: Int64
    package let previousResourceUUID: UUID
    package let replacementResourceUUID: UUID

    func requirePredecessorObservation(_ fact: ClusterDependencyFact) throws {
        try fact.requireValid()
        guard fact.clusterOperationUUID == permit.operationUUID, fact.target == permit.target,
              fact.resourceUUID == previousResourceUUID, fact.sequence == previousObservationSequence,
              fact.restartVerified == nil, [.started, .ready].contains(fact.state),
              fact.observedAtMilliseconds > 0, fact.observedAtMilliseconds <= authorizedAtMilliseconds,
              authorizedAtMilliseconds - fact.observedAtMilliseconds <= ClusterDependencyFactRepository.maximumReadyAgeMilliseconds else {
            throw ClusterDisruptionPermitError.invalidObservation
        }
    }

    package func matchesReadyReplacement(_ fact: ClusterDependencyFact) -> Bool {
        fact.clusterOperationUUID == permit.operationUUID && fact.target == permit.target
            && fact.state == .ready && fact.resourceUUID == replacementResourceUUID
            && fact.sequence > previousObservationSequence && fact.observedAtMilliseconds > authorizedAtMilliseconds
    }
}

package struct ClusterDisruptionObservation: Sendable {
    package let fact: ClusterDependencyFact
    package let assignment: ClusterAssignmentBinding
    package let serverSHA256: String?
    package let receivedAtMilliseconds: Int64

    package init(fact: ClusterDependencyFact, assignment: ClusterAssignmentBinding,
                 serverSHA256: String?, receivedAtMilliseconds: Int64) {
        self.fact = fact
        self.assignment = assignment
        self.serverSHA256 = serverSHA256
        self.receivedAtMilliseconds = receivedAtMilliseconds
    }
}

// Provided by the authenticated worker after it verifies retirement of the exact old resource.
package struct ClusterDisruptionCompletion: Sendable {
    package let dispatch: ClusterDisruptionDispatch
    package let retiredResourceUUID: UUID
    package let replacement: ClusterDisruptionObservation

    package init(dispatch: ClusterDisruptionDispatch, retiredResourceUUID: UUID, replacement: ClusterDisruptionObservation) {
        self.dispatch = dispatch
        self.retiredResourceUUID = retiredResourceUUID
        self.replacement = replacement
    }
}

package enum ClusterDisruptionPermitPhase: Equatable, Sendable {
    case reserved(ClusterDisruptionPermit)
    case dispatched(ClusterDisruptionDispatch)
}

package struct ClusterDisruptionPermitRepository: Sendable {
    let store: SQLiteStateStore

    package init(store: SQLiteStateStore) { self.store = store }

    package func reserve(
        id: UUID, target: ClusterDependencyTarget, operation: ClusterInitialUpJournal.Entry,
        authority: ClusterWorkerRemovalAuthority, observations: [ClusterDisruptionObservation], now: Date
    ) throws -> ClusterDisruptionPermit {
        guard target.nodeUUID != authority.controlNodeUUID else { throw ClusterDisruptionPermitError.invalidScope }
        return try withScope(operation, authority: authority, now: now) { scope, timestamp, connection in
            let permit = try scope.permit(id: id, target: target)
            let rows = try rows(in: scope, on: connection)
            if let row = rows.first(where: { $0.permit.id == id || $0.permit.target == target }) {
                guard row.permit == permit else { throw ClusterDisruptionPermitError.stalePermit }
                return permit
            }
            guard try !ClusterControlRunJournal.hasPendingRun(project: operation.projectUUID, on: connection) else {
                throw ClusterDisruptionPermitError.unresolvedPredecessor
            }
            let facts = try measureBudget(observations, scope: scope, authority: authority, timestamp: timestamp, on: connection)
            try requireBudget(target, scope: scope, rows: rows, facts: facts)
            try connection.run(
                """
                INSERT INTO cluster_disruption_permits (permit_uuid, cluster_operation_uuid, placement_id, mode, reserved_at_ms)
                VALUES (?, ?, ?, 'rollout', ?)
                """,
                bindings: [key(id), key(operation.operationUUID), key(target.placementID), .int64(timestamp)]
            )
            return permit
        }
    }

    package func dispatch(
        _ permit: ClusterDisruptionPermit, operation: ClusterInitialUpJournal.Entry, authority: ClusterWorkerRemovalAuthority,
        replacing previousResource: UUID, with replacementResource: UUID,
        observations: [ClusterDisruptionObservation], now: Date
    ) throws -> ClusterDisruptionDispatch {
        guard previousResource != replacementResource, permit.target.nodeUUID != authority.controlNodeUUID else {
            throw ClusterDisruptionPermitError.invalidScope
        }
        return try withScope(operation, authority: authority, now: now) { scope, timestamp, connection in
            let rows = try rows(in: scope, on: connection)
            guard let row = rows.first(where: { $0.permit == permit }), !row.completed, timestamp >= row.reservedAt else {
                throw ClusterDisruptionPermitError.stalePermit
            }
            if let previous = row.dispatch {
                guard previous.previousResourceUUID == previousResource, previous.replacementResourceUUID == replacementResource else {
                    throw ClusterDisruptionPermitError.stalePermit
                }
                return previous
            }
            let facts = try measureBudget(observations, scope: scope, authority: authority, timestamp: timestamp, on: connection)
            let measured = try requireBudget(permit.target, scope: scope, rows: rows.filter { $0.permit != permit }, facts: facts)
            guard measured.resourceUUID == previousResource,
                  !rows.contains(where: { $0.dispatch?.replacementResourceUUID == replacementResource }),
                  !observations.contains(where: { $0.fact.resourceUUID == replacementResource }) else {
                throw ClusterDisruptionPermitError.invalidObservation
            }
            try connection.run(
                """
                UPDATE cluster_disruption_permits SET dispatched_at_ms = ?, previous_observation_sequence = ?,
                    previous_resource_uuid = ?, promoted_resource_uuid = ?
                WHERE permit_uuid = ? AND dispatched_at_ms IS NULL
                """,
                bindings: [.int64(timestamp), .int64(measured.sequence), key(previousResource), key(replacementResource), key(permit.id)]
            )
            try requireChanged(on: connection)
            return ClusterDisruptionDispatch(
                permit: permit, authorizedAtMilliseconds: timestamp, previousObservationSequence: measured.sequence,
                previousResourceUUID: previousResource, replacementResourceUUID: replacementResource
            )
        }
    }

    package func complete(
        _ receipt: ClusterDisruptionCompletion, operation: ClusterInitialUpJournal.Entry,
        authority: ClusterWorkerRemovalAuthority, now: Date
    ) throws {
        let dispatch = receipt.dispatch
        let proof = receipt.replacement
        guard dispatch.permit.target.nodeUUID != authority.controlNodeUUID else {
            throw ClusterDisruptionPermitError.invalidScope
        }
        try withScope(operation, authority: authority, now: now) { scope, timestamp, connection in
            guard let row = try rows(in: scope, on: connection).first(where: { $0.dispatch == dispatch }),
                  proof.assignment == dispatch.permit.assignment, receipt.retiredResourceUUID == dispatch.previousResourceUUID,
                  dispatch.matchesReadyReplacement(proof.fact),
                  proof.receivedAtMilliseconds > dispatch.authorizedAtMilliseconds else {
                throw ClusterDisruptionPermitError.completionUnverified
            }
            if row.completed { return }
            _ = try measuredFacts([proof], scope: scope, authority: authority, timestamp: timestamp, on: connection)
            try connection.run(
                "UPDATE cluster_disruption_permits SET completed_at_ms = ? WHERE permit_uuid = ? AND completed_at_ms IS NULL",
                bindings: [.int64(timestamp), key(row.permit.id)]
            )
            try requireChanged(on: connection)
            try EventLedger.insertReplicaReplacement(row.permit, timestamp: now, on: connection)
        }
    }

    package func cancelReservation(
        _ permit: ClusterDisruptionPermit, operation: ClusterInitialUpJournal.Entry, authority: ClusterWorkerRemovalAuthority, now: Date
    ) throws {
        try withScope(operation, authority: authority, now: now) { scope, _, connection in
            guard try scope.permit(id: permit.id, target: permit.target) == permit else {
                throw ClusterDisruptionPermitError.invalidScope
            }
            guard let row = try rows(in: scope, on: connection).first(where: { $0.permit.id == permit.id }) else { return }
            guard row.permit == permit, row.dispatch == nil else { throw ClusterDisruptionPermitError.stalePermit }
            try connection.run(
                "DELETE FROM cluster_disruption_permits WHERE permit_uuid = ? AND dispatched_at_ms IS NULL",
                bindings: [key(permit.id)]
            )
            try requireChanged(on: connection)
        }
    }

    package func unsettled(
        operation: ClusterInitialUpJournal.Entry, authority: ClusterWorkerRemovalAuthority, now: Date
    ) throws -> [ClusterDisruptionPermitPhase] {
        try withScope(operation, authority: authority, now: now, readOnly: true) { scope, _, connection in
            try rows(in: scope, on: connection).filter { !$0.completed }.map { row in
                row.dispatch.map(ClusterDisruptionPermitPhase.dispatched) ?? .reserved(row.permit)
            }
        }
    }

    package func requireUnsettledDispatch(
        _ dispatch: ClusterDisruptionDispatch, operation: ClusterInitialUpJournal.Entry, authority: ClusterWorkerRemovalAuthority, now: Date
    ) throws {
        try withScope(operation, authority: authority, now: now, readOnly: true) { scope, timestamp, connection in
            guard dispatch.authorizedAtMilliseconds <= timestamp,
                  try rows(in: scope, on: connection).contains(where: { !$0.completed && $0.dispatch == dispatch }) else {
                throw ClusterDisruptionPermitError.stalePermit
            }
        }
    }

    package func requireDispatchBudget(
        _ dispatch: ClusterDisruptionDispatch, operation: ClusterInitialUpJournal.Entry, authority: ClusterWorkerRemovalAuthority,
        observations: [ClusterDisruptionObservation], now: Date
    ) throws {
        try withScope(operation, authority: authority, now: now, readOnly: true) { scope, timestamp, connection in
            let current = try rows(in: scope, on: connection)
            guard current.contains(where: { !$0.completed && $0.dispatch == dispatch }),
                  dispatch.authorizedAtMilliseconds <= timestamp else { throw ClusterDisruptionPermitError.stalePermit }
            try ClusterNodeRepository.requireRolloutTarget(dispatch.permit.target.nodeUUID, now: timestamp, on: connection)
            let facts = try measureBudget(observations, scope: scope, authority: authority, timestamp: timestamp, on: connection)
            try requireAvailability(dispatch.permit.target, scope: scope, rows: current, facts: facts)
        }
    }

    func withScope<Result>(
        _ operation: ClusterInitialUpJournal.Entry, authority: ClusterWorkerRemovalAuthority, now: Date, readOnly: Bool = false,
        _ body: (Scope, Int64, SQLiteConnection) throws -> Result
    ) throws -> Result {
        guard MigrationRunner.latestSchemaVersion >= ClusterDisruptionPermitSchema.version,
              let timestamp = ClusterNodeRepository.milliseconds(now) else {
            throw ClusterDisruptionPermitError.invalidScope
        }
        let scope = try Scope(operation)
        return try store.withValidatedConnection(readOnly: readOnly) { connection in
            try connection.transaction {
                try ClusterInitialUpJournal.requireAuthority(authority, on: connection)
                guard operation.options.matches(authority),
                      try ClusterInitialUpJournal.load(project: operation.projectUUID, on: connection) == operation,
                      try !ClusterInitialUpJournal.hasTeardown(project: operation.projectUUID, on: connection),
                      try !ClusterInitialUpJournal.hasUnfinishedDrain(project: operation.projectUUID, on: connection) else {
                    throw ClusterDisruptionPermitError.invalidScope
                }
                return try body(scope, timestamp, connection)
            }
        }
    }

    func measureBudget(
        _ observations: [ClusterDisruptionObservation], scope: Scope, authority: ClusterWorkerRemovalAuthority,
        timestamp: Int64, on connection: SQLiteConnection
    ) throws -> [UUID: ClusterDependencyFact] {
        let operation = scope.operation
        guard try connection.query(
            """
            SELECT 1 FROM cluster_disruption_permits permit JOIN cluster_operation_groups op USING (cluster_operation_uuid)
            WHERE op.project_uuid = ? AND op.cluster_operation_uuid <> ?
                AND permit.dispatched_at_ms IS NOT NULL AND permit.completed_at_ms IS NULL LIMIT 1
            """,
            bindings: [key(operation.projectUUID), key(operation.operationUUID)]
        ).isEmpty else { throw ClusterDisruptionPermitError.unresolvedPredecessor }
        return try measuredFacts(observations, scope: scope, authority: authority, timestamp: timestamp, on: connection)
    }

    @discardableResult
    func requireBudget(
        _ target: ClusterDependencyTarget, scope: Scope, rows: [Row], facts: [UUID: ClusterDependencyFact]
    ) throws -> ClusterDependencyFact {
        guard let observed = facts[target.placementID], observed.state == .started || observed.state == .ready else {
            throw ClusterDisruptionPermitError.invalidObservation
        }
        try requireAvailability(target, scope: scope, rows: rows, facts: facts)
        return observed
    }

    func requireAvailability(
        _ target: ClusterDependencyTarget, scope: Scope, rows: [Row], facts: [UUID: ClusterDependencyFact]
    ) throws {
        guard let service = scope.placements[target.placementID]?.service, service.update.strategy == .rolling,
              service.update.maxSurge == 0 else { throw ClusterDisruptionPermitError.invalidScope }
        let excluded = Set(rows.filter { !$0.completed }.map { $0.permit.target.placementID }).union([target.placementID])
        let completed: [UUID: ClusterDisruptionDispatch] = Dictionary(uniqueKeysWithValues: rows.compactMap { row in
            guard row.completed, let dispatch = row.dispatch else { return nil }
            return (row.permit.target.placementID, dispatch)
        })
        let available = facts.values.filter {
            let placement = $0.target.placementID
            guard $0.state == .ready, !excluded.contains(placement),
                  scope.placements[placement]?.service.name == service.name else { return false }
            guard let dispatch = completed[placement] else { return true }
            return dispatch.matchesReadyReplacement($0)
        }.count
        let disruption = service.scheduling?.disruption
        let declared = disruption?.minAvailable ?? (service.replicas - (disruption?.maxUnavailable ?? service.replicas))
        guard available >= max(declared, service.replicas - service.update.maxUnavailable) else {
            throw ClusterDisruptionPermitError.budgetExhausted
        }
    }

    func measuredFacts(
        _ observations: [ClusterDisruptionObservation], scope: Scope, authority: ClusterWorkerRemovalAuthority,
        timestamp: Int64, on connection: SQLiteConnection
    ) throws -> [UUID: ClusterDependencyFact] {
        guard observations.count <= scope.placements.count else { throw ClusterDisruptionPermitError.invalidObservation }
        var facts: [UUID: ClusterDependencyFact] = [:]
        var resources: Set<UUID> = []
        var leaves: [UUID: String] = [:]
        let dependencyFacts = ClusterDependencyFactRepository(store: store)
        for observation in observations {
            let fact = observation.fact
            let target = fact.target
            try fact.requireValid()
            guard fact.clusterOperationUUID == scope.operation.operationUUID,
                  fact.restartVerified == nil, fact.observedAtMilliseconds > 0,
                  let placement = scope.placements[target.placementID], placement.target == target,
                  scope.operation.assignments[target.nodeUUID] == observation.assignment,
                  facts.updateValue(fact, forKey: target.placementID) == nil,
                  fact.resourceUUID.map({ resources.insert($0).inserted }) ?? true,
                  observation.receivedAtMilliseconds <= timestamp,
                  fact.observedAtMilliseconds <= observation.receivedAtMilliseconds,
                  fact.observedAtMilliseconds >= timestamp - ClusterDependencyFactRepository.maximumReadyAgeMilliseconds else {
                throw ClusterDisruptionPermitError.invalidObservation
            }
            if target.nodeUUID == authority.controlNodeUUID {
                let local = try dependencyFacts.load(target: target, operation: scope.operation.operationUUID, on: connection)
                guard observation.serverSHA256 == nil, local?.fact == fact,
                      let receivedAt = local?.receivedAt, receivedAt <= observation.receivedAtMilliseconds else {
                    throw ClusterDisruptionPermitError.invalidObservation
                }
                try requireCurrentGeneration(target, on: connection)
                continue
            }
            guard let serverSHA256 = observation.serverSHA256 else { throw ClusterDisruptionPermitError.invalidObservation }
            if let leaf = leaves[target.nodeUUID] {
                guard serverSHA256 == leaf else { throw ClusterDisruptionPermitError.invalidObservation }
                continue
            }
            try ClusterWorkerRemovalRepository.requireActiveWorker(
                target.nodeUUID, authority: authority, presentedLeaf: .server(serverSHA256),
                nowMilliseconds: timestamp, on: connection
            )
            try requireCurrentGeneration(target, on: connection)
            leaves[target.nodeUUID] = serverSHA256
        }
        return facts
    }

    func requireCurrentGeneration(_ target: ClusterDependencyTarget, on connection: SQLiteConnection) throws {
        guard try ClusterInitialUpJournal.latestAssignmentGeneration(project: target.projectUUID, node: target.nodeUUID, on: connection)
                == target.assignmentGeneration else {
            throw ClusterDisruptionPermitError.invalidObservation
        }
    }

    func rows(in scope: Scope, on connection: SQLiteConnection) throws -> [Row] {
        let rows = try connection.query(
            """
            SELECT permit_uuid, placement_id, mode, reserved_at_ms, dispatched_at_ms, completed_at_ms,
                   previous_observation_sequence, previous_resource_uuid, promoted_resource_uuid
            FROM cluster_disruption_permits WHERE cluster_operation_uuid = ?
            ORDER BY reserved_at_ms, permit_uuid LIMIT ?
            """,
            bindings: [key(scope.operation.operationUUID), .int(scope.placements.count + 1)]
        )
        guard rows.count <= scope.placements.count else { throw ClusterDisruptionPermitError.invalidScope }
        return try rows.map { row in
            guard let id = row[0].flatMap(UUID.init(uuidString:)),
                  let placement = row[1].flatMap(UUID.init(uuidString:)).flatMap({ scope.placements[$0] }),
                  row[2] == "rollout", let reservedAt = row[3].flatMap(Int64.init) else {
                throw ClusterDisruptionPermitError.invalidScope
            }
            let permit = try scope.permit(id: id, target: placement.target)
            let dispatch: ClusterDisruptionDispatch?
            if let authorized = row[4].flatMap(Int64.init) {
                guard let sequence = row[6].flatMap(Int64.init), let previous = row[7].flatMap(UUID.init(uuidString:)),
                      let replacement = row[8].flatMap(UUID.init(uuidString:)) else {
                    throw ClusterDisruptionPermitError.invalidScope
                }
                dispatch = ClusterDisruptionDispatch(
                    permit: permit, authorizedAtMilliseconds: authorized, previousObservationSequence: sequence,
                    previousResourceUUID: previous, replacementResourceUUID: replacement
                )
            } else {
                dispatch = nil
            }
            return Row(permit: permit, reservedAt: reservedAt, dispatch: dispatch, completed: row[5] != nil)
        }
    }

    func key(_ id: UUID) -> SQLiteValue { .text(id.uuidString.lowercased()) }

    func requireChanged(on connection: SQLiteConnection) throws {
        guard try connection.query("SELECT changes()") == [["1"]] else { throw ClusterDisruptionPermitError.stalePermit }
    }

    struct Row {
        let permit: ClusterDisruptionPermit
        let reservedAt: Int64
        let dispatch: ClusterDisruptionDispatch?
        let completed: Bool
    }

    struct Scope {
        let operation: ClusterInitialUpJournal.Entry
        let placements: [UUID: (target: ClusterDependencyTarget, service: HostwrightService)]

        init(_ operation: ClusterInitialUpJournal.Entry) throws {
            guard operation.outcomes.values.allSatisfy({ $0.status == .executed }) else {
                throw ClusterDisruptionPermitError.invalidScope
            }
            let manifest = try ManifestValidator.validated(operation.inputs.canonicalManifest)
            let map = try JSONDecoder().decode(StoredPlacementMap.self, from: Data(operation.inputs.canonicalPlacementMapJSON.utf8))
            guard map.projectUUID == operation.projectUUID,
                  Set(map.replicas.map(\.nodeUUID)) == Set(operation.assignments.keys),
                  map.replicas.count == manifest.services.reduce(0, { $0 + $1.replicas }) else {
                throw ClusterDisruptionPermitError.invalidScope
            }
            let services = Dictionary(uniqueKeysWithValues: manifest.services.map { ($0.name, $0) })
            var placements: [UUID: (ClusterDependencyTarget, HostwrightService)] = [:]
            var seen: [String: Set<Int>] = [:]
            for replica in map.replicas {
                guard let service = services[replica.serviceName], replica.replicaIndex < service.replicas,
                      seen[service.name, default: []].insert(replica.replicaIndex).inserted,
                      let binding = operation.assignments[replica.nodeUUID],
                      let id = UUID(uuidString: ClusterOwnershipPlacement.identifier(
                          projectUUID: operation.projectUUID, service: replica.serviceName, replicaIndex: replica.replicaIndex,
                          nodeUUID: replica.nodeUUID, epoch: replica.epoch
                      )) else { throw ClusterDisruptionPermitError.invalidScope }
                let target = try ClusterDependencyTarget(
                    projectUUID: operation.projectUUID, nodeUUID: replica.nodeUUID, placementID: id,
                    placementEpoch: replica.epoch, assignmentGeneration: binding.generation
                )
                guard placements.updateValue((target, service), forKey: id) == nil else {
                    throw ClusterDisruptionPermitError.invalidScope
                }
            }
            self.operation = operation
            self.placements = placements
        }

        func permit(id: UUID, target: ClusterDependencyTarget) throws -> ClusterDisruptionPermit {
            guard placements[target.placementID]?.target == target, let assignment = operation.assignments[target.nodeUUID] else {
                throw ClusterDisruptionPermitError.invalidScope
            }
            return ClusterDisruptionPermit(id: id, operationUUID: operation.operationUUID, target: target, assignment: assignment)
        }
    }
}
