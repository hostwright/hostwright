import Foundation
import HostwrightRuntime
import HostwrightState

extension ClusterAssignedReadinessCollection {
    package func collectControlRemoval(
        _ targets: [ClusterDependencyTarget], binding: ClusterAssignmentBinding, removal: ClusterControlRemoval,
        authority: ClusterWorkerRemovalAuthority, authorize: () throws -> Void
    ) async throws -> [ClusterDependencyFact] {
        let journal = ClusterInitialUpJournal(store: store)
        return try await StateUpgradeService(store: store).withSerializedLifecycleMutation(lockWaitMilliseconds: 30_000) {
            try authorize()
            let assignment = try removal.requireAssignment(journal: journal, binding: binding,
                                                           operation: removal.plan.operationUUID, authority: authority)
            let (group, plan) = try readinessPlan(assignment)
            let facts = ClusterDependencyFactRepository(store: store)
            return try await collectRemoval(targets, assignment: assignment, group: group, plan: plan) { target, resource, observedAt in
                try authorize()
                return try facts.recordControlRemoval(target: target, state: resource == nil ? .unavailable : .removed,
                    resourceUUID: resource, assignment: assignment, plan: removal.plan, schedule: removal.schedule,
                    observedAt: observedAt, now: Date(), authority: authority)
            }
        }
    }

    func collectRemoval(
        _ targets: [ClusterDependencyTarget], assignment: ClusterAcceptedAssignment, group: OperationGroupRecord, plan: LifecyclePlan,
        record: (ClusterDependencyTarget, UUID?, Date) throws -> ClusterDependencyFact
    ) async throws -> [ClusterDependencyFact] {
        guard (1...256).contains(targets.count), Set(targets).count == targets.count,
              group.groupKind == "lifecycle-v1", group.plannedActionType == LifecycleCommand.remove.rawValue,
              plan.command == .remove else { throw ClusterDependencyFactError.invalidFact }
        _ = try ClusterAssignedLifecycleAuthority.requireScope(plan, assignment: assignment)
        let binding = assignment.binding
        let deletes = Dictionary(grouping: plan.nodes.filter { $0.action == .delete }, by: { $0.clusterPlacement?.placementID })
        let candidates = try targets.map { target in
            guard target.projectUUID == binding.projectUUID, target.nodeUUID == assignment.nodeUUID,
                  target.assignmentGeneration == binding.generation,
                  let nodes = deletes[target.placementID], nodes.count == 1, let node = nodes.first,
                  node.clusterPlacement?.epoch == target.placementEpoch,
                  let identifier = node.resourceIdentifier, let resource = UUID(uuidString: node.resourceUUID) else {
                throw ClusterDependencyFactError.unauthorizedSource
            }
            return (node, identifier, resource)
        }
        let steps = try store.operationGroupSteps.load(groupID: group.id).filter { $0.direction == .forward }
        let latest = Dictionary(grouping: steps, by: \.stepKey).compactMapValues(\.last)
        let owners = try store.ownership.clusterContainers(projectUUID: binding.projectUUID, nodeUUID: assignment.nodeUUID)
        let inventory = try await passiveInventory(runtime(plan.providerID), provider: plan.providerID)
        let observedAt = Date()
        return try zip(targets, candidates).map { target, candidate in
            try Task.checkCancellation()
            let (node, identifier, resource) = candidate
            let step = latest[node.key]
            let verified = step?.status == .succeeded && step?.plannedActionType == node.action.rawValue &&
                step?.resourceIdentifier == identifier &&
                step?.stepIdempotencyKey.hasPrefix("\(node.idempotencyKey):forward:") == true
            let owned = owners.contains {
                $0.clusterPlacement?.placementID == target.placementID || $0.resourceUUID == node.resourceUUID ||
                    $0.resourceIdentifier == identifier
            }
            let present = inventory.containers.contains {
                $0.name == identifier || $0.runtimeID == identifier || $0.ownership?.resourceUUID == node.resourceUUID
            }
            return try record(target, verified && !owned && !present ? resource : nil, observedAt)
        }
    }
}
