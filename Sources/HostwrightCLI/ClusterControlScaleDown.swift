import Foundation
import HostwrightReconciler
import HostwrightRuntime
import HostwrightState

package struct ClusterControlScaleDown: Sendable {
    let store: SQLiteStateStore
    let environment: CLIEnvironment

    package init(store: SQLiteStateStore, environment: CLIEnvironment) {
        self.store = store
        self.environment = environment
    }

    package func preview(
        _ offer: ClusterAssignmentOffer, operation: UUID, previous: ClusterInitialUpJournal.Entry, timeoutSeconds: Int,
        authority: ClusterWorkerRemovalAuthority, authorize: @Sendable () throws -> Void
    ) async throws -> LifecyclePlan {
        try authorize()
        let source = try predecessor(previous, authority: authority)
        let ownerSource = try ClusterInitialUpJournal(store: store).verifiedControlScaleDownOwnershipSource(
            binding: source.binding, operation: previous.operationUUID, authority: authority)
        let input = ClusterAssignmentPlanningInput(controlOffer: offer, operationUUID: operation, authority: authority)
        let plan = try await ClusterWorkerSupersededStop(store: store, environment: environment).compile(
            source: source, replacement: input, ownerSource: ownerSource, timeoutSeconds: timeoutSeconds, retiresLocalPlacements: true)
        try authorize()
        return plan
    }

    package func execute(
        _ saved: ClusterInitialUpJournal.ScaleDown, previous: ClusterInitialUpJournal.Entry,
        authority: ClusterWorkerRemovalAuthority, authorize: @escaping @Sendable () throws -> Void
    ) async throws -> LifecycleSagaExecutionResult {
        let entry = saved.entry
        let source = try predecessor(previous, authority: authority)
        guard let binding = entry.assignments[authority.controlNodeUUID], let path = entry.options.sourceManifestPath else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        let journal = ClusterInitialUpJournal(store: store)
        let requireAssignment: @Sendable () throws -> ClusterAcceptedAssignment = {
            try authorize()
            return try journal.requireControlScaleDown(binding: binding, operation: entry.operationUUID,
                confirmation: entry.planSHA256, predecessor: source.binding, manifestPath: path, authority: authority)
        }
        let assignment = try requireAssignment()
        let validate: @Sendable () throws -> Void = {
            guard try requireAssignment() == assignment else { throw ClusterAssignmentStateError.staleAssignment }
        }
        let plan: LifecyclePlan
        if let intent = try store.operationGroups.latest(groupIdempotencyKey: binding.nodePlanSHA256) {
            plan = try LifecyclePersistedIntentCodec.decode(intent.intentJSONRedacted)
        } else {
            let offer = try ClusterAssignmentOffer(assignmentUUID: binding.assignmentUUID, projectUUID: binding.projectUUID,
                generation: binding.generation, fencingToken: binding.fencingToken, inputs: entry.inputs)
            plan = try await preview(offer, operation: entry.operationUUID, previous: previous, timeoutSeconds: entry.options.timeoutSeconds,
                authority: authority, authorize: validate)
        }
        guard plan.planSHA256 == binding.nodePlanSHA256 else { throw ClusterAssignmentStateError.conflictingReplay }
        try validate()
        let intent = try LifecycleSagaExecutor.acceptedWorkerIntent(plan)
        try journal.stageControlScaleDownIntent(intent, binding: binding, operation: entry.operationUUID, confirmation: entry.planSHA256,
            predecessor: source.binding, manifestPath: path, authority: authority)
        let runtime = try environment.runtimeAdapterForProvider(.appleContainerization)
        let effects = ClusterWorkerStopEffects(store: store, runtime: runtime, assignment: assignment, source: source,
            secretStorage: nil, retireControlOwnership: { owner, context in
                guard let leaseOwner = context.leaseOwner else { throw ClusterAssignmentStateError.staleAssignment }
                try journal.retireControlScaleDownOwnership(owner, assignment: assignment, confirmation: entry.planSHA256,
                    predecessor: source.binding, manifestPath: path, group: context.groupID, leaseOwner: leaseOwner, authority: authority)
            }, allowRecording: false, requireCurrent: validate)
        let result = try await LifecycleSagaExecutor(store: store, effects: effects, validator: effects, finalizer: effects)
            .executeControlScaleDown(plan: plan, assignment: assignment, predecessor: source, groupID: intent.id, authorize: validate)
        if result.status == .alreadySucceeded { try await effects.verifyRetired(plan) }
        try validate()
        return result
    }

    private func predecessor(
        _ previous: ClusterInitialUpJournal.Entry, authority: ClusterWorkerRemovalAuthority
    ) throws -> ClusterAcceptedAssignment {
        let node = authority.controlNodeUUID
        guard try hostwrightStateStoreConfiguration(explicitPath: nil, environment: environment).databasePath == store.path,
              let binding = previous.assignments[node], previous.options.controlManifestPath != nil else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        return .init(binding: binding, inputs: previous.inputs, nodeUUID: node, controlNodeUUID: node, clusterOperationUUID: previous.operationUUID)
    }
}
