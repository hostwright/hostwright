import Foundation
import HostwrightReconciler
import HostwrightRuntime
import HostwrightState

package struct ClusterWorkerLifecyclePlanning: Sendable {
    private let environment: CLIEnvironment

    package init(environment: CLIEnvironment) {
        self.environment = environment
    }

    package func plan(
        options: LifecycleCLIOptions, binding: ClusterAssignmentBinding, operationUUID: UUID,
        assignmentGenerations: [UUID: Int64]
    ) throws -> LifecyclePlan {
        guard options.dryRun, options.confirmationPlanSHA256 == nil else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        let store = SQLiteStateStore(configuration: try hostwrightStateStoreConfiguration(
            explicitPath: options.stateDatabasePath, environment: environment
        ))
        guard let assignment = try ClusterWorkerAssignmentJournal(store: store).current(project: binding.projectUUID),
              assignment.binding == binding, assignment.clusterOperationUUID == operationUUID else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        return try prepare(options: options, input: ClusterAssignmentPlanningInput(accepted: assignment)) { preparation in
            try LifecycleCommandPlanCompiler().compileAssigned(
                options: options, preparation: preparation, store: store, binding: binding,
                operationUUID: operationUUID, assignmentGenerations: assignmentGenerations,
                runtimePreparedSlice: true
            )
        }.compiled.plan
    }

    package func preview(
        options: LifecycleCLIOptions, offer: ClusterAssignmentOffer, operationUUID: UUID,
        assignmentGenerations: [UUID: Int64], authority: ClusterWorkerAssignmentAuthority
    ) throws -> LifecyclePlan {
        guard options.dryRun, options.confirmationPlanSHA256 == nil else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        let store = SQLiteStateStore(configuration: try hostwrightStateStoreConfiguration(
            explicitPath: options.stateDatabasePath, environment: environment
        ))
        return try ClusterWorkerAssignmentJournal(store: store).preview(offer, operationUUID: operationUUID, authority: authority) { input in
            let assigned = try ClusterWorkerPlacementPlanner.placement(
                for: input, assignmentGenerations: assignmentGenerations, mode: LifecycleCommandPlanCompiler.assignedMode(options.command)
            )
            return try prepare(options: options, input: input) { preparation in
                try LifecycleCommandPlanCompiler().compileOffered(
                    options: options, preparation: preparation, store: store, input: input, assigned: assigned
                )
            }.compiled.plan
        }
    }

    package func executeOffer(
        options: LifecycleCLIOptions, offer: ClusterAssignmentOffer, operationUUID: UUID,
        assignmentGenerations: [UUID: Int64], authority: ClusterWorkerAssignmentAuthority,
        requireLiveSession: @escaping @Sendable () throws -> Void = {}
    ) async throws -> LifecycleSagaExecutionResult {
        guard !options.dryRun, let confirmation = options.confirmationPlanSHA256,
              environment.lifecycleScheduler != nil else { throw ClusterAssignmentStateError.invalidAuthority }
        let binding = try offer.confirmed(nodePlanSHA256: confirmation)
        let store = SQLiteStateStore(configuration: try hostwrightStateStoreConfiguration(
            explicitPath: options.stateDatabasePath, environment: environment
        ))
        let journal = ClusterWorkerAssignmentJournal(store: store)
        if try journal.current(project: offer.projectUUID)?.binding != binding {
            let planned = try preview(
                options: previewOptions(options), offer: offer, operationUUID: operationUUID,
                assignmentGenerations: assignmentGenerations, authority: authority
            )
            guard planned.planSHA256 == confirmation else {
                throw LifecycleCommandRunnerError.confirmationMismatch(expected: planned.planSHA256, provided: confirmation)
            }
        }
        _ = try journal.accept(
            binding, inputs: offer.inputs, operationUUID: operationUUID, authority: authority, requireLiveSession: requireLiveSession
        )
        return try await executeAccepted(
            options: options, binding: binding, operationUUID: operationUUID,
            assignmentGenerations: assignmentGenerations, authority: authority, requireLiveSession: requireLiveSession
        )
    }

    private func previewOptions(_ options: LifecycleCLIOptions) -> LifecycleCLIOptions {
        LifecycleCLIOptions(
            command: options.command, manifestPath: options.manifestPath, serviceNames: options.serviceNames,
            stateDatabasePath: options.stateDatabasePath, dryRun: true,
            runtimeProvider: options.runtimeProvider, timeoutSeconds: options.timeoutSeconds, parallelism: options.parallelism,
            workloadProfileID: options.workloadProfileID, workloadProfileSHA256: options.workloadProfileSHA256
        )
    }

    package func executeAccepted(
        options: LifecycleCLIOptions, binding: ClusterAssignmentBinding, operationUUID: UUID,
        assignmentGenerations: [UUID: Int64], authority: ClusterWorkerAssignmentAuthority,
        requireLiveSession: @escaping @Sendable () throws -> Void = {}
    ) async throws -> LifecycleSagaExecutionResult {
        guard !options.dryRun, options.confirmationPlanSHA256 == binding.nodePlanSHA256,
              let scheduler = environment.lifecycleScheduler else {
            throw ClusterAssignmentStateError.invalidAuthority
        }
        let store = SQLiteStateStore(configuration: try hostwrightStateStoreConfiguration(
            explicitPath: options.stateDatabasePath, environment: environment
        ))
        return try await ClusterWorkerAssignmentJournal(store: store).withCurrent(
            binding, operationUUID: operationUUID, authority: authority
        ) { assignment in
            try requireLiveSession()
            let existing = try store.operationGroups.latest(groupIdempotencyKey: binding.nodePlanSHA256)
            if let group = existing, group.status == .succeeded {
                let plan = try LifecyclePersistedIntentCodec.decode(group.intentJSONRedacted)
                guard group.operationID == operationUUID.uuidString.lowercased(),
                      group.fencingToken == binding.fencingToken.uuidString.lowercased(),
                      group.planHash == binding.nodePlanSHA256, plan.planSHA256 == binding.nodePlanSHA256,
                      plan.clusterScope?.nodeUUID == assignment.nodeUUID else {
                    throw ClusterAssignmentStateError.invalidBinding
                }
                return LifecycleSagaExecutionResult(
                    status: .alreadySucceeded, operationID: group.operationID, groupID: group.id,
                    planSHA256: plan.planSHA256, checkpoint: group.checkpoint,
                    completedNodeKeys: plan.nodes.map(\.key), recoveryHintRedacted: ""
                )
            }
            let input = ClusterAssignmentPlanningInput(accepted: assignment)
            let assigned = try ClusterWorkerPlacementPlanner.placement(
                for: input, assignmentGenerations: assignmentGenerations, mode: LifecycleCommandPlanCompiler.assignedMode(options.command)
            )
            let initialOptions = previewOptions(options)
            let preparation: LifecycleCommandPreparation
            let compiled: LifecycleCompiledCommand
            if options.command == .up, let group = existing {
                let plan = try LifecyclePersistedIntentCodec.decode(group.intentJSONRedacted)
                guard group.operationID == operationUUID.uuidString.lowercased(), group.planHash == binding.nodePlanSHA256,
                      group.fencingToken == binding.fencingToken.uuidString.lowercased(), plan.planSHA256 == binding.nodePlanSHA256,
                      plan.command == .up, plan.clusterScope == assigned.scope else {
                    throw ClusterAssignmentStateError.invalidBinding
                }
                (compiled, preparation) = try restoreUp(
                    plan, options: initialOptions, input: input, placement: assigned
                )
            } else {
                let compiler = LifecycleCommandPlanCompiler()
                let prepared = try prepare(options: initialOptions, input: input) { preparation in
                    try compiler.compileOffered(
                        options: initialOptions, preparation: preparation, store: store, input: input, assigned: assigned
                    )
                }
                preparation = prepared.preparation
                compiled = try compiler.compileAssigned(
                    options: options, preparation: preparation, store: store, binding: binding, operationUUID: operationUUID,
                    assignmentGenerations: assignmentGenerations, runtimePreparedSlice: true
                )
            }
            var worker = environment
            worker.lifecycleScheduler = LifecycleSchedulerContext(
                subjectID: scheduler.subjectID, authorize: scheduler.authorize,
                refresh: {
                    let snapshot = try scheduler.refresh()
                    guard snapshot.capacity.nodeID == assignment.nodeUUID else { throw ClusterAssignmentStateError.invalidAuthority }
                    return snapshot
                }
            )
            worker.lifecycleOperationIdempotencyKeySHA256 = nil
            let inherited = RuntimeActivationAuthority.validator
            return try RuntimeActivationAuthority.$validator.withValue({
                try inherited?()
                do { try requireLiveSession() }
                catch { throw CancellationError() }
            }) {
                try LifecycleLiveDriver(environment: worker, options: options).execute(
                    compiled: compiled, preparation: preparation, options: options,
                    cluster: ClusterLifecycleExecutionContext(assignment: assignment, sessionAuthority: authority)
                )
            }
        }
    }

    private func restoreUp(
        _ plan: LifecyclePlan, options: LifecycleCLIOptions, input: ClusterAssignmentPlanningInput,
        placement: ClusterAssignedPlacement
    ) throws -> (LifecycleCompiledCommand, LifecycleCommandPreparation) {
        let driver = LifecycleLiveDriver(environment: environment, options: options)
        let fresh = try driver.prepare(options: options, assignment: input)
        guard fresh.projectID == plan.projectID, fresh.projectResourceUUID == plan.projectResourceUUID,
              fresh.projectGeneration == plan.projectGeneration, fresh.providerID == plan.providerID,
              fresh.providerGeneration == plan.providerGeneration, fresh.capabilitySHA256 == plan.capabilitySHA256,
              fresh.manifestSHA256 == plan.manifestSHA256 else { throw ClusterAssignmentStateError.invalidBinding }
        let placements = try placement.slice.ownershipPlacements()
        func desiredByNode(_ preparation: LifecycleCommandPreparation) throws -> [String: DesiredRuntimeService] {
            let services = Dictionary(grouping: preparation.desiredState.services) { placements[$0.identity]?.placementID }
            var desired: [String: DesiredRuntimeService] = [:]
            for node in plan.nodes where node.desiredSpecificationJSONRedacted != "{}" {
                guard let placement = node.clusterPlacement,
                      let candidates = services[placement.placementID], candidates.count == 1,
                      let service = candidates.first, placements[service.identity] == placement else {
                    throw ClusterAssignmentStateError.invalidBinding
                }
                desired[node.key] = service
            }
            return desired
        }
        let initial = LifecycleCompiledCommand(plan: plan, desiredServicesByNodeKey: try desiredByNode(fresh), localImageRequirements: [])
        let prepared = try LifecycleImageLockBinder.bind(
            preparation: fresh, initialCompiled: initial, options: options, resolve: driver.localImageEvidence
        )
        let desired = try desiredByNode(prepared)
        for node in plan.nodes {
            let specification = try desired[node.key].map(LifecycleRevisionCodec.redactedDesiredJSON(for:)) ?? "{}"
            guard try node.matchesDesiredSpecification(specification) else { throw ClusterAssignmentStateError.invalidBinding }
        }
        return (LifecycleCompiledCommand(plan: plan, desiredServicesByNodeKey: desired, localImageRequirements: []), prepared)
    }

    private func prepare(
        options: LifecycleCLIOptions, input: ClusterAssignmentPlanningInput,
        compile: (LifecycleCommandPreparation) throws -> LifecycleCompiledCommand
    ) throws -> (compiled: LifecycleCompiledCommand, preparation: LifecycleCommandPreparation) {
        let driver = LifecycleLiveDriver(environment: environment, options: options)
        let preparation = try driver.prepare(options: options, assignment: input)
        let initial = try compile(preparation)
        let locked = try LifecycleImageLockBinder.bind(
            preparation: preparation, initialCompiled: initial, options: options, resolve: driver.localImageEvidence
        )
        return (try compile(locked), locked)
    }
}
