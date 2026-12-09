import Foundation
import HostwrightState

extension ClusterAssignedReadinessCollection {
    struct RetainedEvidence {
        let group: OperationGroupRecord
        let plan: LifecyclePlan
        let ownedPlacements: [UUID?: [LifecyclePlanNode]]

        func matches(_ owner: OwnershipRecord) -> Bool {
            guard let placement = owner.clusterPlacement else { return false }
            return ownedPlacements[placement.placementID, default: []].contains { node in
                node.clusterPlacement == placement && node.resourceUUID == owner.resourceUUID &&
                    node.resourceIdentifier == owner.resourceIdentifier && node.resourceGeneration == owner.resourceGeneration &&
                    node.fencingToken == owner.fencingToken
            }
        }
    }

    func retainedReadinessEvidence(
        currentPlan: LifecyclePlan, group: OperationGroupRecord, assignment: ClusterAcceptedAssignment,
        journal: ClusterWorkerAssignmentJournal, authority: ClusterWorkerAssignmentAuthority
    ) throws -> RetainedEvidence? {
        guard currentPlan.clusterScope?.supersededStop != nil else { return nil }
        guard currentPlan.command == .stop, group.groupKind == "lifecycle-v1", group.plannedActionType == "stop", group.status == .succeeded,
              group.checkpoint == "verified", group.lockOwner == nil, group.lockExpiresAt == nil else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        let source = try journal.verifiedStopOwnershipSource(assignment, authority: authority)
        let evidence = try retainedEvidence(from: source, for: assignment)
        _ = try ClusterAssignedLifecycleAuthority(assignment: source, session: authority, store: store, plan: evidence.plan)
        return evidence
    }

    func retainedControlEvidence(
        plan: LifecyclePlan, assignment: ClusterAcceptedAssignment, journal: ClusterInitialUpJournal,
        authority: ClusterWorkerRemovalAuthority
    ) throws -> RetainedEvidence? {
        let scope = try ClusterAssignedLifecycleAuthority.requireScope(plan, assignment: assignment)
        if scope.supersededStop == nil {
            guard plan.command == .up, scope.down == nil else { throw ClusterAssignmentStateError.invalidBinding }
            return nil
        }
        guard plan.command == .stop, let stop = scope.supersededStop, stop.retiresLocalPlacements == true,
              stop.assignmentUUID == assignment.binding.assignmentUUID, scope.down == nil else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        let source = try journal.verifiedControlScaleDownOwnershipSource(binding: assignment.binding,
            operation: assignment.clusterOperationUUID, authority: authority)
        guard (stop.retainedOwnershipFence ?? stop.predecessorFence) == source.binding.fencingToken else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        return try retainedEvidence(from: source, for: assignment)
    }

    private func retainedEvidence(from source: ClusterAcceptedAssignment, for assignment: ClusterAcceptedAssignment) throws -> RetainedEvidence {
        let (up, plan) = try verifiedReplicaPlan(source)
        let scope = try ClusterAssignedLifecycleAuthority.requireScope(plan, assignment: source)
        guard up.groupKind == "lifecycle-v1", up.plannedActionType == "up", plan.command == .up,
              scope.supersededStop == nil, scope.down == nil, scope.start == nil else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        let original = try ClusterSupersededStopPlan.placementMap(source.inputs, project: source.binding.projectUUID)
        let replacement = try ClusterSupersededStopPlan.placementMap(assignment.inputs, project: assignment.binding.projectUUID)
        let retained = Set(original.replicas).intersection(replacement.replicas).filter { $0.nodeUUID == assignment.nodeUUID }
        let placements = Set(retained.map { $0.placementID(projectUUID: assignment.binding.projectUUID) })
        let nodes = plan.nodes.filter { node in
            (node.action == .create || node.action == .start) &&
                node.clusterPlacement.map { placements.contains($0.placementID.uuidString.lowercased()) } == true
        }
        return RetainedEvidence(group: up, plan: plan, ownedPlacements: Dictionary(grouping: nodes) { $0.clusterPlacement?.placementID })
    }
}
