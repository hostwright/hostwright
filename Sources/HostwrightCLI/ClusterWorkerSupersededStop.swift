import Foundation
import HostwrightCore
import HostwrightReconciler
import HostwrightRuntime
import HostwrightState

package struct ClusterWorkerSupersededStop: Sendable {
    private let store: SQLiteStateStore
    private let environment: CLIEnvironment
    private let journal: ClusterWorkerAssignmentJournal

    package init(store: SQLiteStateStore, environment: CLIEnvironment) {
        self.store = store
        self.environment = environment
        journal = ClusterWorkerAssignmentJournal(store: store)
    }

    package func preview(
        _ offer: ClusterAssignmentOffer, operation: UUID, predecessor: ClusterAssignmentBinding, previousOperation: UUID,
        timeoutSeconds: Int, authority: ClusterWorkerAssignmentAuthority, retainsLocalPlacements: Bool = false, retiresLocalPlacements: Bool = false
    ) async throws -> LifecyclePlan {
        guard try hostwrightStateStoreConfiguration(explicitPath: nil, environment: environment).databasePath == store.path,
              let source = try journal.current(project: predecessor.projectUUID),
              source.binding == predecessor, source.clusterOperationUUID == previousOperation else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        let ownerSource = try journal.verifiedStopOwnershipSource(source, authority: authority)
        try journal.requireCurrent(source, authority: authority)
        let input = try journal.preview(offer, operationUUID: operation, authority: authority) { $0 }
        let plan = try await compile(source: source, replacement: input, ownerSource: ownerSource, timeoutSeconds: timeoutSeconds,
            retainsLocalPlacements: retainsLocalPlacements, retiresLocalPlacements: retiresLocalPlacements)
        try journal.requireCurrent(source, authority: authority)
        return plan
    }

    func compile(
        source: ClusterAcceptedAssignment, replacement: ClusterAssignmentPlanningInput, ownerSource: ClusterAcceptedAssignment,
        timeoutSeconds: Int, retainsLocalPlacements: Bool = false, retiresLocalPlacements: Bool
    ) async throws -> LifecyclePlan {
        let owned = ownerSource.binding
        guard let group = try store.operationGroups.latest(groupIdempotencyKey: owned.nodePlanSHA256),
              group.groupKind == "lifecycle-v1", group.plannedActionType == "up", group.status == .succeeded, group.checkpoint == "verified",
              group.planHash == owned.nodePlanSHA256, group.lockOwner == nil, group.lockExpiresAt == nil,
              group.operationID == ownerSource.clusterOperationUUID.uuidString.lowercased(),
              group.fencingToken == owned.fencingToken.uuidString.lowercased() else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        let sourcePlan = try LifecyclePersistedIntentCodec.decode(group.intentJSONRedacted)
        let allowRecording = environment.clusterWorkerResetRuntimeMode.allowsRecordingInventory
        let runtime = try environment.runtimeAdapterForProvider(allowRecording ? sourcePlan.providerID : .appleContainerization)
        let capability = try await runtime.capabilitySnapshot()
        let inventory = try await ClusterWorkerStopEffects.inventory(from: runtime, expectedCapabilitySHA256: capability.canonicalSHA256,
                                                                      retainsLocalPlacements: retainsLocalPlacements || retiresLocalPlacements, allowRecording: allowRecording)
        let owners = try store.ownership.clusterContainers(projectUUID: source.binding.projectUUID, nodeUUID: source.nodeUUID)
        let plan = try ClusterSupersededStopPlan.compile(
            source: source, replacement: replacement, ownerSource: ownerSource, sourcePlan: sourcePlan,
            owners: owners, inventory: inventory, capability: capability, timeoutSeconds: timeoutSeconds,
            retainsLocalPlacements: retainsLocalPlacements, retiresLocalPlacements: retiresLocalPlacements, allowRecording: allowRecording
        )
        if retiresLocalPlacements {
            for node in plan.nodes where node.action == .stop {
                try ClusterWorkerStopEffects.requireRetirementDependentsReleased(node, project: plan.projectResourceUUID, store: store)
            }
        }
        return plan
    }

    package func execute(
        _ offer: ClusterAssignmentOffer, operation: UUID, predecessor: ClusterAssignmentBinding, previousOperation: UUID,
        timeoutSeconds: Int, confirmation: String, authority: ClusterWorkerAssignmentAuthority,
        retainsLocalPlacements: Bool = false, retiresLocalPlacements: Bool = false,
        requireLiveSession: @escaping @Sendable () throws -> Void
    ) async throws -> LifecycleSagaExecutionResult {
        let inherited = RuntimeActivationAuthority.validator
        let validate: @Sendable () throws -> Void = {
            try Task.checkCancellation()
            try inherited?()
            try requireLiveSession()
        }
        try validate()
        let binding = try offer.confirmed(nodePlanSHA256: confirmation)
        let plan: LifecyclePlan
        if try journal.current(project: offer.projectUUID)?.binding == binding {
            guard let saved = try store.operationGroups.latest(groupIdempotencyKey: confirmation) else {
                throw ClusterAssignmentStateError.staleAssignment
            }
            plan = try LifecyclePersistedIntentCodec.decode(saved.intentJSONRedacted)
        } else {
            plan = try await preview(offer, operation: operation, predecessor: predecessor, previousOperation: previousOperation,
                                     timeoutSeconds: timeoutSeconds, authority: authority, retainsLocalPlacements: retainsLocalPlacements,
                                     retiresLocalPlacements: retiresLocalPlacements)
        }
        guard plan.planSHA256 == confirmation, let scope = plan.clusterScope, scope.operationUUID == operation,
              let stop = scope.supersededStop, stop.assignmentUUID == offer.assignmentUUID,
              stop.predecessor == predecessor.assignmentUUID, stop.predecessorOperation == previousOperation,
              stop.predecessorFence == predecessor.fencingToken, (stop.retainsLocalPlacements == true) == retainsLocalPlacements,
              (stop.retiresLocalPlacements == true) == retiresLocalPlacements,
              plan.nodes.allSatisfy({ $0.timeoutSeconds == timeoutSeconds }) else {
            throw ClusterPlanCommitmentError.confirmationMismatch
        }
        let intent = try LifecycleSagaExecutor.acceptedWorkerIntent(plan)
        _ = try journal.acceptSupersededStop(
            binding, replacing: predecessor, previousOperation: previousOperation, inputs: offer.inputs,
            operationUUID: operation, authority: authority, intent: intent, retiresLocalPlacements: retiresLocalPlacements, requireLiveSession: validate
        )
        guard let assignment = try journal.current(project: offer.projectUUID), assignment.binding == binding else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        let source = try journal.predecessorForSupersededStop(successor: assignment, authority: authority)
        let allowRecording = environment.clusterWorkerResetRuntimeMode.allowsRecordingInventory
        let runtime = try environment.runtimeAdapterForProvider(allowRecording ? plan.providerID : .appleContainerization)
        let effects = ClusterWorkerStopEffects(store: store, runtime: runtime, assignment: assignment, source: source,
                                                secretStorage: environment.clusterWorkerSecretStorage, retireControlOwnership: nil, allowRecording: allowRecording) {
            try validate()
            try journal.requireCurrent(assignment, authority: authority)
        }
        let executor = LifecycleSagaExecutor(store: store, effects: effects, validator: effects, finalizer: effects)
        let result = try await executor.executeAssigned(
            plan: plan, binding: binding, authority: authority, groupID: intent.id, lockOwner: UUID().uuidString.lowercased()
        )
        if result.status == .alreadySucceeded {
            try await journal.withCurrent(binding, operationUUID: operation, authority: authority) { _ in
                if retiresLocalPlacements { try await effects.verifyRetired(plan) }
                else { try await effects.verifyStopped(plan) }
            }
        }
        try validate()
        try journal.requireCurrent(assignment, authority: authority)
        return result
    }
}
