import Foundation
import HostwrightCluster
import HostwrightReconciler
import HostwrightState

extension ClusterWorkerLifecyclePlanning {
    package func previewStart(
        options: LifecycleCLIOptions, offer: ClusterAssignmentOffer, operationUUID: UUID,
        assignmentGenerations: [UUID: Int64], start: ClusterWorkerPlanSliceRequest.Start, authority: ClusterWorkerAssignmentAuthority,
        imageTrust: ClusterDelegatedImageTrustBundle? = nil
    ) throws -> LifecyclePlan {
        guard options.command == .start, options.dryRun, options.confirmationPlanSHA256 == nil else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        let stopped = start.predecessor
        guard stopped.projectUUID == offer.projectUUID, stopped.generation < Int64.max,
              offer.generation == stopped.generation + 1, offer.assignmentUUID != stopped.assignmentUUID,
              offer.fencingToken != stopped.fencingToken, operationUUID != start.previousOperationUUID else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        let store = SQLiteStateStore(configuration: try hostwrightStateStoreConfiguration(
            explicitPath: options.stateDatabasePath, environment: environment
        ))
        let journal = ClusterWorkerAssignmentJournal(store: store)
        guard let previous = try journal.current(project: stopped.projectUUID), previous.binding == stopped,
              previous.inputs == offer.inputs, previous.clusterOperationUUID == start.previousOperationUUID else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        try journal.requireCompletedTeardown(stopped, operation: start.previousOperationUUID, authority: authority, kind: start.previousKind)
        let plan = try preview(options: options, offer: offer, operationUUID: operationUUID,
            assignmentGenerations: assignmentGenerations, authority: authority, imageTrust: imageTrust,
            start: Self.startScope(offer: offer, start: start))
        try journal.requireCompletedTeardown(stopped, operation: start.previousOperationUUID, authority: authority, kind: start.previousKind)
        return plan
    }

    package func executeStart(
        options: LifecycleCLIOptions, offer: ClusterAssignmentOffer, operationUUID: UUID,
        assignmentGenerations: [UUID: Int64], start: ClusterWorkerPlanSliceRequest.Start, authority: ClusterWorkerAssignmentAuthority,
        imageTrust: ClusterDelegatedImageTrustBundle? = nil, requireLiveSession: @escaping @Sendable () throws -> Void
    ) async throws -> LifecycleSagaExecutionResult {
        guard options.command == .start, !options.dryRun, let confirmation = options.confirmationPlanSHA256,
              environment.lifecycleScheduler != nil else { throw ClusterAssignmentStateError.invalidAuthority }
        let binding = try offer.confirmed(nodePlanSHA256: confirmation)
        let store = SQLiteStateStore(configuration: try hostwrightStateStoreConfiguration(
            explicitPath: options.stateDatabasePath, environment: environment
        ))
        let journal = ClusterWorkerAssignmentJournal(store: store)
        try requireLiveSession()
        let plan: LifecyclePlan
        if try journal.current(project: binding.projectUUID)?.binding == binding {
            guard let saved = try store.operationGroups.latest(groupIdempotencyKey: confirmation) else {
                throw ClusterAssignmentStateError.staleAssignment
            }
            plan = try LifecyclePersistedIntentCodec.decode(saved.intentJSONRedacted)
        } else {
            plan = try previewStart(options: previewOptions(options), offer: offer, operationUUID: operationUUID,
                assignmentGenerations: assignmentGenerations, start: start, authority: authority, imageTrust: imageTrust)
        }
        guard plan.command == .start, plan.planSHA256 == binding.nodePlanSHA256, plan.clusterScope?.operationUUID == operationUUID,
              plan.clusterScope?.start == Self.startScope(offer: offer, start: start),
              plan.clusterScope?.imageTrustPolicySHA256 == imageTrust?.policySHA256 else {
            throw ClusterPlanCommitmentError.confirmationMismatch
        }
        try requireLiveSession()
        _ = try journal.acceptStart(binding, replacing: start.predecessor, stoppedOperation: start.previousOperationUUID,
            inputs: offer.inputs, operationUUID: operationUUID, authority: authority, intent: LifecycleSagaExecutor.acceptedWorkerIntent(plan),
            kind: start.previousKind, imageTrust: imageTrust, requireLiveSession: requireLiveSession)
        return try await executeAccepted(options: options, binding: binding, operationUUID: operationUUID,
            assignmentGenerations: assignmentGenerations, authority: authority, requireLiveSession: requireLiveSession)
    }

    private static func startScope(offer: ClusterAssignmentOffer, start: ClusterWorkerPlanSliceRequest.Start) -> ClusterLifecyclePlanScope.Start {
        .init(assignmentUUID: offer.assignmentUUID, previousAssignmentUUID: start.predecessor.assignmentUUID,
              previousOperationUUID: start.previousOperationUUID, previousKind: start.previousKind)
    }
}
