import Foundation
import HostwrightState

struct ClusterAssignedLifecycleAuthority: Sendable {
    private let journal: ClusterWorkerAssignmentJournal
    private let assignment: ClusterAcceptedAssignment
    private let session: ClusterWorkerAssignmentAuthority
    let facts: ClusterDependencyFactRepository
    let factScope: ClusterDependencyFactScope

    init(
        assignment: ClusterAcceptedAssignment, session: ClusterWorkerAssignmentAuthority,
        store: SQLiteStateStore, plan: LifecyclePlan
    ) throws {
        let binding = assignment.binding
        guard let scope = plan.clusterScope,
              plan.projectResourceUUID == binding.projectUUID.uuidString.lowercased(),
              plan.manifestSHA256 == binding.manifestSHA256, plan.planSHA256 == binding.nodePlanSHA256,
              scope.assignmentGeneration == binding.generation,
              scope.placementMapSHA256 == binding.placementMapSHA256, scope.fencingToken == binding.fencingToken,
              scope.nodeUUID == assignment.nodeUUID, scope.operationUUID == assignment.clusterOperationUUID else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        journal = ClusterWorkerAssignmentJournal(store: store)
        self.assignment = assignment
        self.session = session
        facts = ClusterDependencyFactRepository(store: store)
        factScope = try ClusterDependencyFactScope(assignment: assignment, targets: Set(scope.remoteGates.map(\.required)))
    }

    func requireCurrent() throws {
        try journal.requireCurrent(assignment, authority: session)
    }

    func blockedNodes(in nodes: [LifecyclePlanNode], plan: LifecyclePlan, now: Date) throws -> [LifecyclePlanNode] {
        guard let scope = plan.clusterScope else { throw ClusterAssignmentStateError.invalidBinding }
        try requireCurrent()
        let gatesByPlacement = Dictionary(grouping: scope.remoteGates, by: \.waitingPlacementID)
        return try nodes.filter { node in
            guard let placement = node.clusterPlacement else { throw ClusterAssignmentStateError.invalidBinding }
            for gate in gatesByPlacement[placement.placementID, default: []] {
                guard let fact = try facts.freshFact(target: gate.required, scope: factScope, now: now),
                      try gate.matches(fact, operationUUID: scope.operationUUID) else { return true }
            }
            return false
        }
    }
}
