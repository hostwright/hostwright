import Foundation
import HostwrightRuntime
import HostwrightState

extension ClusterAssignedReadinessCollection {
    package func recordControlTeardownWave(
        binding: ClusterAssignmentBinding, operation: UUID, down: ClusterControlDownWave, authority: ClusterWorkerRemovalAuthority,
        latencyMilliseconds: UInt64? = nil, authorize: @escaping @Sendable () throws -> Void
    ) async throws -> ClusterInitialUpJournal.Teardown {
        let journal = ClusterInitialUpJournal(store: store)
        return try await StateUpgradeService(store: store).withSerializedLifecycleMutation(lockWaitMilliseconds: 30_000) {
            try authorize()
            let assignment = try down.requireAssignment(journal: journal, binding: binding, operation: operation, authority: authority)
            guard let group = try store.operationGroups.latest(groupIdempotencyKey: binding.nodePlanSHA256),
                  (group.status == .succeeded && group.checkpoint == "verified") ||
                      (group.status == .interrupted && group.checkpoint.hasSuffix(":cluster-teardown-wave-wait")),
                  group.operationID == operation.uuidString.lowercased(),
                  group.fencingToken == binding.fencingToken.uuidString.lowercased(), group.planHash == binding.nodePlanSHA256 else {
                throw ClusterAssignmentStateError.staleAssignment
            }
            let plan = try LifecyclePersistedIntentCodec.decode(group.intentJSONRedacted)
            let scope = try ClusterAssignedLifecycleAuthority.requireScope(plan, assignment: assignment)
            guard plan.command.rawValue == down.kind.rawValue, let downScope = scope.down, downScope.assignmentUUID == binding.assignmentUUID,
                  downScope.previousAssignmentUUID == down.wave.predecessor.assignmentUUID,
                  downScope.previousOperationUUID == down.previousOperation, try downScope.scheduleSHA256 == down.schedule.sha256() else {
                throw ClusterAssignmentStateError.invalidBinding
            }
            let steps = try store.operationGroupSteps.load(groupID: group.id).filter { $0.direction == .forward }
            let latest = Dictionary(grouping: steps, by: \.stepKey).compactMapValues(\.last)
            let owners = try store.ownership.clusterContainers(projectUUID: binding.projectUUID, nodeUUID: assignment.nodeUUID)
            let inventory = try await passiveInventory(runtime(plan.providerID), provider: plan.providerID)
            let targets = down.schedule.waves[down.wave.index].filter { $0.nodeUUID == assignment.nodeUUID }
            let allowedFences = Set([down.wave.predecessor.fencingToken, binding.fencingToken].map { $0.uuidString.lowercased() })
            let predecessor = ClusterAcceptedAssignment(binding: down.wave.predecessor, inputs: assignment.inputs,
                nodeUUID: assignment.nodeUUID, controlNodeUUID: assignment.controlNodeUUID, clusterOperationUUID: down.previousOperation)
            let priorStarts: [LifecyclePlanNode]
            if let prior = try? verifiedReplicaPlan(predecessor).1, prior.command == .start,
               let priorScope = try? ClusterAssignedLifecycleAuthority.requireScope(prior, assignment: predecessor), priorScope.start != nil {
                priorStarts = prior.nodes.filter { $0.action == .start }
            } else {
                priorStarts = []
            }
            for target in targets {
                let actions = plan.nodes.filter { $0.clusterPlacement == target }
                let matchingOwners = owners.filter { owner in
                    owner.clusterPlacement == target && owner.providerGeneration == plan.providerGeneration &&
                        RuntimeProviderBinding.stableID(for: owner.runtimeAdapter) == plan.providerID &&
                        (allowedFences.contains(owner.fencingToken) || priorStarts.contains {
                            $0.clusterPlacement == target && $0.resourceUUID == owner.resourceUUID &&
                                $0.resourceGeneration == owner.resourceGeneration && $0.resourceIdentifier == owner.resourceIdentifier
                        })
                }
                guard matchingOwners.count == 1, let owner = matchingOwners.first,
                      try OwnershipAuthorityMetadata.decode(from: owner.metadataJSONRedacted)?.deletionTimestamp == nil,
                      actions.allSatisfy({ node in
                          guard let step = latest[node.key] else { return false }
                          return step.status == .succeeded && step.plannedActionType == node.action.rawValue &&
                              step.resourceIdentifier == node.resourceIdentifier && node.resourceUUID == owner.resourceUUID &&
                              node.resourceGeneration == owner.resourceGeneration && node.resourceIdentifier == owner.resourceIdentifier
                      }),
                      let native = Self.ownedContainer(in: inventory, owner: owner, provider: plan.providerID, promoted: nil) ??
                          Self.ownedContainer(in: inventory, owner: owner, provider: plan.providerID, promoted: nil,
                                              authorizedFence: binding.fencingToken.uuidString.lowercased()),
                      native.lifecycle == .stopped || native.lifecycle == .exited else {
                    throw ClusterAssignmentStateError.staleAssignment
                }
            }
            try authorize()
            return try journal.recordVerifiedControlTeardownReceipt(binding: binding, operation: operation,
                predecessor: down.wave.predecessor, previousOperation: down.previousOperation, wave: down.wave.index,
                placements: Set(targets.map(\.placementID)), schedule: down.schedule, manifestPath: down.manifestPath,
                authority: authority, operatorGeneration: down.operatorGeneration, latencyMilliseconds: latencyMilliseconds, kind: down.kind)
        }
    }
}
