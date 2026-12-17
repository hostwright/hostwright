import Foundation
import HostwrightManifest
import HostwrightState

package struct ClusterAssignedDownWave: Sendable {
    package let predecessor: ClusterAssignmentBinding
    package let index: Int

    package init(predecessor: ClusterAssignmentBinding, index: Int) {
        self.predecessor = predecessor
        self.index = index
    }
}

struct ClusterAssignedLifecycleAuthority: Sendable {
    private let validateCurrent: @Sendable () throws -> Void
    private let wavePlacements: [UUID: ClusterOwnershipPlacement]?
    private let earlierPlacements: [UUID: ClusterOwnershipPlacement]
    let facts: ClusterDependencyFactRepository
    let factScope: ClusterDependencyFactScope?
    private let controlEvidence: ClusterControlDependencyEvidence?

    init(
        assignment: ClusterAcceptedAssignment, session: ClusterWorkerAssignmentAuthority,
        store: SQLiteStateStore, plan: LifecyclePlan, downWave: ClusterAssignedDownWave? = nil
    ) throws {
        let binding = assignment.binding
        let scope = try Self.requireScope(plan, assignment: assignment)
        let journal = ClusterWorkerAssignmentJournal(store: store)
        if let stop = scope.supersededStop {
            guard plan.command == .stop, scope.down == nil, scope.remoteGates.isEmpty else {
                throw ClusterAssignmentStateError.invalidBinding
            }
            let prior = try journal.predecessorForSupersededStop(successor: assignment, authority: session)
            guard stop.assignmentUUID == assignment.binding.assignmentUUID,
                  stop.predecessor == prior.binding.assignmentUUID, stop.predecessorOperation == prior.clusterOperationUUID,
                  stop.predecessorFence == prior.binding.fencingToken else { throw ClusterAssignmentStateError.invalidBinding }
            if let ownerFence = stop.retainedOwnershipFence {
                let ownerSource = try journal.verifiedStopOwnershipSource(assignment, authority: session, startingAtPredecessor: true)
                guard ownerFence == ownerSource.binding.fencingToken, ownerFence != prior.binding.fencingToken else {
                    throw ClusterAssignmentStateError.invalidBinding
                }
            }
            // The last replica can move off this worker. Its predecessor authorizes the stop,
            // but the replacement placement grants no readiness authority to the departing worker.
            factScope = nil
        } else {
            factScope = try ClusterDependencyFactScope(assignment: assignment, targets: Set(scope.remoteGates.map(\.required)))
        }
        if let downWave {
            guard let down = scope.down, down.assignmentUUID == binding.assignmentUUID,
                  down.previousAssignmentUUID == downWave.predecessor.assignmentUUID else {
                throw ClusterAssignmentStateError.invalidBinding
            }
            let previous = try journal.predecessorForDown(downWave.predecessor, operationUUID: down.previousOperationUUID,
                                                          successor: assignment, authority: session, kind: plan.command == .stop ? .stop : .down)
            let manifest = try ManifestValidator.validated(previous.inputs.canonicalManifest)
            let map = try JSONDecoder().decode(ClusterPlacementMap.self, from: Data(previous.inputs.canonicalPlacementMapJSON.utf8))
            let schedule = try ClusterReplicaActionGraph(manifest: manifest, placements: map, controlNodeUUID: previous.controlNodeUUID)
                .downReplicaSchedule()
            guard try schedule.sha256() == down.scheduleSHA256, schedule.waves.indices.contains(downWave.index) else {
                throw ClusterAssignmentStateError.invalidBinding
            }
            (wavePlacements, earlierPlacements) = try Self.placements(in: schedule, wave: downWave.index, node: assignment.nodeUUID)
        } else {
            wavePlacements = nil
            earlierPlacements = [:]
        }
        validateCurrent = { try journal.requireCurrent(assignment, authority: session) }
        facts = ClusterDependencyFactRepository(store: store)
        controlEvidence = nil
    }

    init(
        controlAssignment: ClusterAcceptedAssignment, store: SQLiteStateStore, plan: LifecyclePlan,
        downWave: (schedule: ClusterDownReplicaSchedule, wave: ClusterAssignedDownWave)? = nil,
        controlEvidence: ClusterControlDependencyEvidence? = nil, wholeSliceCommand: LifecycleCommand = .up,
        validateCurrent: @escaping @Sendable () throws -> Void
    ) throws {
        let scope = try Self.requireScope(plan, assignment: controlAssignment)
        guard controlAssignment.nodeUUID == controlAssignment.controlNodeUUID,
              scope.supersededStop == nil, scope.remoteGates.isEmpty || controlEvidence != nil else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        try controlEvidence?.requireScope(scope)
        if let downWave {
            guard plan.command == .down || plan.command == .stop, let down = scope.down,
                  down.assignmentUUID == controlAssignment.binding.assignmentUUID,
                  down.previousAssignmentUUID == downWave.wave.predecessor.assignmentUUID,
                  try down.scheduleSHA256 == downWave.schedule.sha256() else { throw ClusterAssignmentStateError.invalidBinding }
            (wavePlacements, earlierPlacements) = try Self.placements(in: downWave.schedule, wave: downWave.wave.index,
                                                                     node: controlAssignment.nodeUUID)
        } else {
            guard plan.command == wholeSliceCommand, scope.down == nil else { throw ClusterAssignmentStateError.invalidBinding }
            wavePlacements = nil
            earlierPlacements = [:]
        }
        self.validateCurrent = validateCurrent
        facts = ClusterDependencyFactRepository(store: store)
        factScope = nil
        self.controlEvidence = controlEvidence
    }

    init(
        controlScaleDown assignment: ClusterAcceptedAssignment, predecessor: ClusterAcceptedAssignment,
        store: SQLiteStateStore, plan: LifecyclePlan, validateCurrent: @escaping @Sendable () throws -> Void
    ) throws {
        let scope = try Self.requireScope(plan, assignment: assignment)
        guard assignment.nodeUUID == assignment.controlNodeUUID, predecessor.nodeUUID == assignment.nodeUUID,
              plan.command == .stop, scope.down == nil, scope.remoteGates.isEmpty,
              let stop = scope.supersededStop, stop.retiresLocalPlacements == true,
              stop.assignmentUUID == assignment.binding.assignmentUUID, stop.predecessor == predecessor.binding.assignmentUUID,
              stop.predecessorOperation == predecessor.clusterOperationUUID, stop.predecessorFence == predecessor.binding.fencingToken else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        self.validateCurrent = validateCurrent
        wavePlacements = nil
        earlierPlacements = [:]
        facts = ClusterDependencyFactRepository(store: store)
        factScope = nil
        controlEvidence = nil
    }

    private static func placements(in schedule: ClusterDownReplicaSchedule, wave index: Int, node: UUID) throws
        -> (current: [UUID: ClusterOwnershipPlacement], earlier: [UUID: ClusterOwnershipPlacement]) {
        guard schedule.waves.indices.contains(index) else { throw ClusterAssignmentStateError.invalidBinding }
        let current = schedule.waves[index].filter { $0.nodeUUID == node }
        guard !current.isEmpty else { throw ClusterAssignmentStateError.invalidBinding }
        let earlier = schedule.waves.prefix(index).joined().filter { $0.nodeUUID == node }
        return (Dictionary(uniqueKeysWithValues: current.map { ($0.placementID, $0) }),
                Dictionary(uniqueKeysWithValues: earlier.map { ($0.placementID, $0) }))
    }

    static func requireScope(_ plan: LifecyclePlan, assignment: ClusterAcceptedAssignment) throws -> ClusterLifecyclePlanScope {
        let binding = assignment.binding
        guard let scope = plan.clusterScope, plan.projectResourceUUID == binding.projectUUID.uuidString.lowercased(),
              plan.manifestSHA256 == binding.manifestSHA256, plan.planSHA256 == binding.nodePlanSHA256,
              scope.assignmentGeneration == binding.generation, scope.placementMapSHA256 == binding.placementMapSHA256,
              scope.fencingToken == binding.fencingToken, scope.nodeUUID == assignment.nodeUUID,
              scope.operationUUID == assignment.clusterOperationUUID else { throw ClusterAssignmentStateError.invalidBinding }
        return scope
    }

    func requireCurrent() throws {
        try validateCurrent()
    }

    func isOutsideDownWave(_ node: LifecyclePlanNode) -> Bool {
        guard let wavePlacements else { return false }
        return node.clusterPlacement.map { wavePlacements[$0.placementID] != $0 } ?? true
    }

    func firstUnverifiedEarlierDownNode(in plan: LifecyclePlan, completed: Set<String>) -> LifecyclePlanNode? {
        guard !earlierPlacements.isEmpty else { return nil }
        return plan.nodes.first { node in
            !completed.contains(node.key) && node.clusterPlacement.map { earlierPlacements[$0.placementID] == $0 } == true
        }
    }

    func executionWave(
        from ready: [LifecyclePlanNode], plan: LifecyclePlan, loadSteps: () throws -> [OperationGroupStepRecord]
    ) throws -> [LifecyclePlanNode] {
        let blocked = try blockedNodes(in: ready, plan: plan, now: Date())
        guard let firstBlocked = blocked.first else { return Array(ready.prefix(plan.parallelism)) }
        let blockedKeys = Set(blocked.map(\.key))
        let steps = try loadSteps().filter { $0.direction == .forward }
        let latest = Dictionary(grouping: steps, by: \.stepKey).compactMapValues(\.last)
        // Reobserve work already in flight before starting an independent effect.
        let recovery = ready.filter { latest[$0.key]?.status == .started || latest[$0.key]?.status == .failed }
        if !recovery.isEmpty { return Array(recovery.prefix(plan.parallelism)) }
        let eligible = ready.filter { !blockedKeys.contains($0.key) }
        return eligible.isEmpty ? [firstBlocked] : Array(eligible.prefix(plan.parallelism))
    }

    func blockedNodes(in nodes: [LifecyclePlanNode], plan: LifecyclePlan, now: Date) throws -> [LifecyclePlanNode] {
        guard let scope = plan.clusterScope else { throw ClusterAssignmentStateError.invalidBinding }
        try requireCurrent()
        let gatesByPlacement = Dictionary(grouping: scope.remoteGates, by: \.waitingPlacementID)
        return try nodes.filter { node in
            guard let placement = node.clusterPlacement else { throw ClusterAssignmentStateError.invalidBinding }
            if isOutsideDownWave(node) { return true }
            for gate in gatesByPlacement[placement.placementID, default: []] {
                if let factScope {
                    guard let fact = try facts.freshFact(target: gate.required, scope: factScope, now: now),
                          try gate.matches(fact, operationUUID: scope.operationUUID) else { return true }
                } else if try controlEvidence?.matches(gate, operation: scope.operationUUID, now: now) != true {
                    return true
                }
            }
            return false
        }
    }
}
