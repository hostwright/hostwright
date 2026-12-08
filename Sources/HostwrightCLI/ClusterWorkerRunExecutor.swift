import Foundation
import HostwrightReconciler
import HostwrightRuntime
import HostwrightState

package struct ClusterWorkerRunExecutor: Sendable {
    private let store: SQLiteStateStore
    private let runtime: AppleContainerizationRuntimeAdapter

    package init(store: SQLiteStateStore, runtime: AppleContainerizationRuntimeAdapter) {
        self.store = store
        self.runtime = runtime
    }

    package func execute(
        _ intent: ClusterWorkerRunIntent, plan: LifecyclePlan, authority: ClusterWorkerAssignmentAuthority,
        requireLink: @escaping @Sendable () throws -> Void
    ) async throws -> ClusterWorkerRunJournal.Phase {
        let validate = liveAuthority(requireLink)
        try validate()
        return try await ClusterWorkerAssignmentJournal(store: store).withCurrent(
            intent.assignment, operationUUID: intent.baseOperationUUID, authority: authority
        ) { assignment in
            try await executeApproved(intent, plan: plan, assignment: assignment, authority: .worker(authority), authorize: validate)
        }
    }

    package func executeFresh(
        _ intent: ClusterWorkerRunIntent, plan: LifecyclePlan, canonicalManifest: String,
        authority: ClusterWorkerAssignmentAuthority, requireLink: @escaping @Sendable () throws -> Void
    ) async throws -> ClusterWorkerRunJournal.Phase {
        guard intent.nodeUUID == authority.nodeUUID else { throw ClusterAssignmentStateError.invalidAuthority }
        return try await executeFresh(intent, plan: plan, canonicalManifest: canonicalManifest, authority: .worker(authority),
                                      requireLink: requireLink)
    }

    private func executeFresh(
        _ intent: ClusterWorkerRunIntent, plan: LifecyclePlan, canonicalManifest: String,
        authority: ClusterWorkerRunJournal.Authority, requireLink: @escaping @Sendable () throws -> Void
    ) async throws -> ClusterWorkerRunJournal.Phase {
        let validate = liveAuthority(requireLink)
        try validate()
        guard intent.fresh == true,
              intent.ownership.projectGeneration == 1, intent.ownership.providerGeneration == 1,
              intent.ownership.resourceGeneration == 1 else { throw ClusterAssignmentStateError.invalidBinding }
        let image = try proposedImage(intent, plan: plan)
        let template = try ClusterWorkerRunPlanner.freshTemplate(operation: intent.operationUUID, binding: intent.assignment,
            canonicalManifest: canonicalManifest, service: intent.serviceName, node: intent.nodeUUID)
        let (expected, service) = try ClusterWorkerRunPlanner.makeFreshPlan(operation: intent.operationUUID,
            base: intent.baseOperationUUID, binding: intent.assignment, template: template, node: intent.nodeUUID,
            image: image, timeoutSeconds: Int(intent.timeoutSeconds))
        guard plan == expected else { throw ClusterAssignmentStateError.invalidBinding }
        return try await StateUpgradeService(store: store).withSerializedLifecycleMutation(lockWaitMilliseconds: 30_000) {
            try await execute(intent, service: service, assignment: nil, authority: authority, requireLink: validate)
        }
    }

    package func executeControl(
        _ approved: ClusterControlRunPlan, plan: LifecyclePlan, authority: ClusterWorkerRemovalAuthority,
        canonicalManifest: String? = nil, authorize: @escaping @Sendable () throws -> Void
    ) async throws -> ClusterWorkerRunJournal.Phase {
        if approved.fresh == true {
            guard let canonicalManifest, approved.nodeUUID == authority.controlNodeUUID else { throw ClusterAssignmentStateError.invalidBinding }
            return try await executeFresh(approved.workerIntent(), plan: plan, canonicalManifest: canonicalManifest,
                                          authority: .control(authority), requireLink: authorize)
        }
        let validate = liveAuthority(authorize)
        try validate()
        guard let path = approved.authority.controlManifestPath else { throw ClusterAssignmentStateError.invalidBinding }
        return try await StateUpgradeService(store: store).withSerializedLifecycleMutation(lockWaitMilliseconds: 30_000) {
            let assignment = try ClusterControlRunJournal(store: store).localAssignment(approved.assignment,
                operation: approved.baseOperationUUID, authority: authority, manifestPath: path)
            return try await executeApproved(approved.workerIntent(), plan: plan, assignment: assignment,
                authority: .control(authority), authorize: validate)
        }
    }

    private func executeApproved(
        _ intent: ClusterWorkerRunIntent, plan: LifecyclePlan, assignment: ClusterAcceptedAssignment,
        authority: ClusterWorkerRunJournal.Authority, authorize: @escaping @Sendable () throws -> Void
    ) async throws -> ClusterWorkerRunJournal.Phase {
        let image = try proposedImage(intent, plan: plan)
        let prior = try ClusterWorkerRunPlanner(store: store, runtime: runtime).basePlan(assignment)
        guard prior.projectGeneration == intent.ownership.projectGeneration,
              prior.providerGeneration == intent.ownership.providerGeneration,
              prior.capabilitySHA256 == intent.capabilitySHA256,
              intent.ownership.resourceGeneration == 1 else { throw ClusterAssignmentStateError.invalidBinding }
        let service = try ClusterWorkerRunSpecification.service(
            identity: intent.identity, projectUUID: intent.ownership.projectUUID, assignment: assignment, image: image, store: store
        )
        let expected = try ClusterWorkerRunPlanner.makePlan(operation: intent.operationUUID, assignment: assignment,
            prior: prior, service: service, timeoutSeconds: Int(intent.timeoutSeconds))
        guard plan == expected else { throw ClusterAssignmentStateError.invalidBinding }
        return try await execute(intent, service: service, assignment: assignment, authority: authority, requireLink: authorize)
    }

    private func proposedImage(_ intent: ClusterWorkerRunIntent, plan: LifecyclePlan) throws -> RuntimeImageDigestLock {
        try intent.validate()
        guard plan.command == .run, plan.planSHA256 == intent.nodePlanSHA256,
              let create = plan.nodes.first(where: { $0.action == .create }) else { throw ClusterAssignmentStateError.invalidBinding }
        let proposed = try LifecycleRevisionCodec.decodeRedactedDesiredJSON(create.desiredSpecificationJSONRedacted)
        guard proposed.identity == intent.identity, let image = proposed.imageLock,
              image.nodeUUID == intent.nodeUUID, image.providerID == intent.ownership.providerID,
              image.capabilitySHA256 == intent.capabilitySHA256, image.descriptorDigest == intent.imageDescriptorDigest,
              proposed.image == image.resolvedReference,
              proposed.environment.allSatisfy({ !$0.isSensitive && $0.secretReference == nil }) else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        return image
    }

    private func liveAuthority(_ authorize: @escaping @Sendable () throws -> Void) -> @Sendable () throws -> Void {
        let inherited = RuntimeActivationAuthority.validator
        return {
            try Task.checkCancellation()
            try inherited?()
            try authorize()
        }
    }

    private func execute(
        _ intent: ClusterWorkerRunIntent, service: DesiredRuntimeService, assignment: ClusterAcceptedAssignment?,
        authority: ClusterWorkerRunJournal.Authority, requireLink: @escaping @Sendable () throws -> Void
    ) async throws -> ClusterWorkerRunJournal.Phase {
        let journal = ClusterWorkerRunJournal(store: store)
        let initial = try journal.admit(intent, assignment: assignment, authority: authority, requireLink: requireLink)
        if case .finished = initial { return initial }
        let confirmation = RuntimeMutationConfirmation(confirmed: true, reason: "Confirmed cluster one-off run",
            planHash: intent.nodePlanSHA256, manifestHash: intent.assignment.manifestSHA256, context: intent.runtimeContext)
        let identifier = intent.identity.managedResourceIdentifier

        func inventory() async throws -> RuntimeInventory {
            try requireLink()
            return try await runtime.passiveInventory(expectedCapabilitySHA256: intent.capabilitySHA256)
        }
        func observe(afterCreateDeadline: Bool = false) async throws -> ClusterWorkerRunJournal.Phase {
            try requireLink()
            if afterCreateDeadline, let bounded = try? await runtime.observeAfterRunCreateDeadline(.init(resourceIdentifier: identifier,
                dispatchDeadlineMilliseconds: intent.dispatchDeadlineMilliseconds), expectedCapabilitySHA256: intent.capabilitySHA256) {
                return try journal.observe(intent, assignment: assignment, authority: authority, inventory: bounded,
                    afterRunCreateDeadline: true, requireLink: requireLink)
            }
            return try journal.observe(intent, assignment: assignment, authority: authority, inventory: await inventory(), requireLink: requireLink)
        }
        func authorized(_ phase: ClusterWorkerRunJournal.Phase, requiresDispatchWindow: Bool = true) -> @Sendable () throws -> Void {
            {
                try journal.requirePhase(phase, intent: intent, assignment: assignment, authority: authority, requireLink: requireLink)
                if requiresDispatchWindow, Date().timeIntervalSince1970 * 1_000 >= Double(intent.dispatchDeadlineMilliseconds) {
                    throw ClusterAssignmentStateError.staleAssignment
                }
            }
        }

        if initial == .admitted, try journal.claimCreate(intent, assignment: assignment, authority: authority,
            inventory: await inventory(), requireLink: requireLink) {
            let action = PlannedRuntimeAction(kind: .create, identity: service.identity, resourceIdentifier: identifier,
                isDestructive: false, summary: "Create isolated cluster run container", desiredService: service)
            _ = try await RuntimeActivationAuthority.$validator.withValue(authorized(.creating)) {
                try await runtime.executeRunCreate(action, confirmation: confirmation, dispatchDeadlineMilliseconds: intent.dispatchDeadlineMilliseconds)
            }
        }
        let expiredCreate = initial == .creating && Int64(Date().timeIntervalSince1970 * 1_000) >= intent.dispatchDeadlineMilliseconds
        var phase = try await observe(afterCreateDeadline: expiredCreate)
        if case .starting(let instance) = phase {
            let proof = ContainerizationHelperInstancePayload(resourceIdentifier: identifier,
                runtimeInstanceUUID: instance, expectedOwnership: intent.ownership)
            let request = ContainerizationHelperRunPayload(instance: proof, timeoutSeconds: intent.timeoutSeconds)
            _ = try await RuntimeActivationAuthority.$validator.withValue(authorized(phase)) {
                try await runtime.startExactInstanceToExit(request, identity: service.identity, confirmation: confirmation)
            }
            phase = try await observe()
        }
        if case .removing(let instance, _) = phase {
            let proof = ContainerizationHelperInstancePayload(resourceIdentifier: identifier,
                runtimeInstanceUUID: instance, expectedOwnership: intent.ownership)
            _ = try await RuntimeActivationAuthority.$validator.withValue(authorized(phase, requiresDispatchWindow: false)) {
                try await runtime.deleteExactInactiveInstance(proof, identity: service.identity, confirmation: confirmation)
            }
            phase = try await observe()
        }
        return phase
    }
}
