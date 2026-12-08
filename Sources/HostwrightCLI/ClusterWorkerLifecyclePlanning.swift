import Foundation
import HostwrightCluster
import HostwrightCore
import HostwrightManifest
import HostwrightNetworking
import HostwrightReconciler
import HostwrightRuntime
import HostwrightState

package struct ClusterWorkerLifecyclePlanning: Sendable {
    let environment: CLIEnvironment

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
                runtimePreparedSlice: true, namedVolumeSources: namedVolumeSources
            )
        }.compiled.plan
    }

    package func preview(
        options: LifecycleCLIOptions, offer: ClusterAssignmentOffer, operationUUID: UUID,
        assignmentGenerations: [UUID: Int64], authority: ClusterWorkerAssignmentAuthority,
        imageTrust: ClusterDelegatedImageTrustBundle? = nil, start: ClusterLifecyclePlanScope.Start? = nil,
        endpointSlice: ClusterServiceEndpointSlice? = nil
    ) throws -> LifecyclePlan {
        guard options.dryRun, options.confirmationPlanSHA256 == nil, (options.command == .start) == (start != nil) else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        let store = SQLiteStateStore(configuration: try hostwrightStateStoreConfiguration(
            explicitPath: options.stateDatabasePath, environment: environment
        ))
        return try ClusterWorkerAssignmentJournal(store: store).preview(offer, operationUUID: operationUUID, authority: authority) { input in
            let assigned = try ClusterWorkerPlacementPlanner.placement(
                for: input, assignmentGenerations: assignmentGenerations, mode: LifecycleCommandPlanCompiler.assignedMode(options.command),
                imageTrustPolicySHA256: imageTrust?.policySHA256, start: start, endpointSlice: endpointSlice, namedVolumeSources: namedVolumeSources
            )
            let preview = try prepare(options: options, input: input) { preparation in
                if options.command == .rm || start != nil {
                    try Self.requireStoppedReplicas(preparation, slice: assigned.slice)
                }
                return try LifecycleCommandPlanCompiler().compileOffered(
                    options: options, preparation: preparation, store: store, input: input, assigned: assigned
                )
            }
            let plan = preview.compiled.plan
            try ClusterWorkerImageTrust.validateOffer(imageTrust, offer: offer, input: input, placement: assigned.slice, plan: plan)
            try ClusterWorkerImageTrust.requirePlanLocks(plan)
            if options.command == .up, preview.preparation.desiredState.services.contains(where: {
                $0.environment.contains { $0.secretReference != nil }
            }) {
                guard environment.clusterSecretDeliveryEnabled == true else {
                    throw HostwrightDiagnostic(code: .secretDenied, message: "Cluster secret delivery is disabled on this worker.")
                }
                let binding = try offer.confirmed(nodePlanSHA256: plan.planSHA256)
                do {
                    _ = try ClusterWorkerSecretStaging.bindings(plan: plan, assignment: binding, inputs: offer.inputs)
                } catch {
                    throw HostwrightDiagnostic(
                        code: .secretDenied, message: "A retained worker workload requires a fresh create before starting with cluster secrets."
                    )
                }
            }
            return plan
        }
    }

    package func previewDown(
        options: LifecycleCLIOptions, offer: ClusterAssignmentOffer, operationUUID: UUID,
        assignmentGenerations: [UUID: Int64], predecessor: ClusterAssignmentBinding, previousOperation: UUID,
        scheduleSHA256: String, authority: ClusterWorkerAssignmentAuthority
    ) throws -> LifecyclePlan {
        guard options.command == .down || options.command == .stop, options.dryRun, options.confirmationPlanSHA256 == nil,
              offer.projectUUID == predecessor.projectUUID, predecessor.generation < Int64.max,
              offer.generation == predecessor.generation + 1, operationUUID != previousOperation else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        let store = SQLiteStateStore(configuration: try hostwrightStateStoreConfiguration(
            explicitPath: options.stateDatabasePath, environment: environment
        ))
        let journal = ClusterWorkerAssignmentJournal(store: store)
        guard let previous = try journal.current(project: predecessor.projectUUID), previous.binding == predecessor,
              previous.clusterOperationUUID == previousOperation, previous.inputs == offer.inputs else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        try journal.requireCurrent(previous, authority: authority)
        let plan = try journal.preview(offer, operationUUID: operationUUID, authority: authority) { input in
            let assigned = try ClusterWorkerPlacementPlanner.placement(
                for: input, assignmentGenerations: assignmentGenerations, mode: .down,
                down: .init(assignmentUUID: offer.assignmentUUID, previousAssignmentUUID: predecessor.assignmentUUID, previousOperationUUID: previousOperation,
                            scheduleSHA256: scheduleSHA256), namedVolumeSources: namedVolumeSources
            )
            return try prepare(options: options, input: input) { preparation in
                try LifecycleCommandPlanCompiler().compileOffered(
                    options: options, preparation: preparation, store: store, input: input, assigned: assigned
                )
            }.compiled.plan
        }
        try journal.requireCurrent(previous, authority: authority)
        return plan
    }

    package func previewRemoval(
        options: LifecycleCLIOptions, offer: ClusterAssignmentOffer, operationUUID: UUID, assignmentGenerations: [UUID: Int64],
        down: ClusterAssignmentBinding, downOperation: UUID, authority: ClusterWorkerAssignmentAuthority, cleanup: Bool = false
    ) throws -> LifecyclePlan {
        guard options.command == .rm, offer.projectUUID == down.projectUUID, down.generation < Int64.max,
              offer.generation == down.generation + 1, offer.assignmentUUID != down.assignmentUUID,
              offer.fencingToken != down.fencingToken, operationUUID != downOperation else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        guard offer.inputs.manifestSHA256 == down.manifestSHA256,
              offer.inputs.placementMapSHA256 == down.placementMapSHA256 else { throw ClusterAssignmentStateError.invalidBinding }
        let store = SQLiteStateStore(configuration: try hostwrightStateStoreConfiguration(
            explicitPath: options.stateDatabasePath, environment: environment
        ))
        let journal = ClusterWorkerAssignmentJournal(store: store)
        try journal.requireCompletedDown(down, operation: downOperation, authority: authority)
        let plan = try preview(options: options, offer: offer, operationUUID: operationUUID,
                               assignmentGenerations: assignmentGenerations, authority: authority)
        if cleanup { try Self.requireCleanupEligibility(plan, project: offer.projectUUID, store: store) }
        try journal.requireCompletedDown(down, operation: downOperation, authority: authority)
        return plan
    }

    package func executeRemoval(
        options: LifecycleCLIOptions, offer: ClusterAssignmentOffer, operationUUID: UUID, assignmentGenerations: [UUID: Int64],
        down: ClusterAssignmentBinding, downOperation: UUID, authority: ClusterWorkerAssignmentAuthority, cleanup: Bool = false,
        requireLiveSession: @escaping @Sendable () throws -> Void
    ) async throws -> LifecycleSagaExecutionResult {
        guard options.command == .rm, !options.dryRun, let confirmation = options.confirmationPlanSHA256,
              environment.lifecycleScheduler != nil else { throw ClusterAssignmentStateError.invalidAuthority }
        let binding = try offer.confirmed(nodePlanSHA256: confirmation)
        let store = SQLiteStateStore(configuration: try hostwrightStateStoreConfiguration(
            explicitPath: options.stateDatabasePath, environment: environment
        ))
        let journal = ClusterWorkerAssignmentJournal(store: store)
        try requireLiveSession()
        let plan: LifecyclePlan
        if try journal.current(project: offer.projectUUID)?.binding == binding {
            guard let saved = try store.operationGroups.latest(groupIdempotencyKey: confirmation) else {
                throw ClusterAssignmentStateError.staleAssignment
            }
            plan = try LifecyclePersistedIntentCodec.decode(saved.intentJSONRedacted)
        } else {
            plan = try previewRemoval(options: previewOptions(options), offer: offer, operationUUID: operationUUID,
                                      assignmentGenerations: assignmentGenerations, down: down, downOperation: downOperation,
                                      authority: authority, cleanup: cleanup)
        }
        guard plan.command == .remove, plan.planSHA256 == confirmation,
              !plan.nodes.isEmpty, plan.nodes.allSatisfy({ $0.action == .delete }) else {
            throw LifecycleCommandRunnerError.confirmationMismatch(expected: plan.planSHA256, provided: confirmation)
        }
        let requireRemovalAuthority: @Sendable () throws -> Void = {
            try requireLiveSession()
            if cleanup { try Self.requireCleanupEligibility(plan, project: offer.projectUUID, store: store) }
        }
        try requireRemovalAuthority()
        let intent = try LifecycleSagaExecutor.acceptedWorkerIntent(plan)
        _ = try journal.acceptRemoval(binding, replacing: down, downOperation: downOperation, inputs: offer.inputs,
            operationUUID: operationUUID, authority: authority, intent: intent, requireLiveSession: requireLiveSession)
        return try await executeAccepted(options: options, binding: binding, operationUUID: operationUUID,
                                        assignmentGenerations: assignmentGenerations, authority: authority,
                                        requireLiveSession: requireRemovalAuthority)
    }

    package func previewControlUp(
        options: LifecycleCLIOptions, offer: ClusterAssignmentOffer, operationUUID: UUID,
        assignmentGenerations: [UUID: Int64], authority: ClusterWorkerRemovalAuthority
    ) throws -> LifecyclePlan {
        guard options.command == .up, options.dryRun, options.confirmationPlanSHA256 == nil else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        let store = SQLiteStateStore(configuration: try hostwrightStateStoreConfiguration(
            explicitPath: options.stateDatabasePath, environment: environment
        ))
        let membership = ClusterWorkerRemovalRepository(store: store)
        guard try membership.controlAuthority() == authority else { throw ClusterAssignmentStateError.invalidAuthority }
        let input = ClusterAssignmentPlanningInput(controlOffer: offer, operationUUID: operationUUID, authority: authority)
        let assigned = try ClusterWorkerPlacementPlanner.placement(
            for: input, assignmentGenerations: assignmentGenerations, mode: .up,
            bindMountBaseDirectory: manifestBaseDirectory(for: options.manifestPath), namedVolumeSources: namedVolumeSources
        )
        let plan = try prepare(options: options, input: input) { preparation in
            try LifecycleCommandPlanCompiler().compileOffered(
                options: options, preparation: preparation, store: store, input: input, assigned: assigned
            )
        }.compiled.plan
        guard try membership.controlAuthority() == authority else { throw ClusterAssignmentStateError.invalidAuthority }
        return plan
    }

    package func executeControlUp(
        options: LifecycleCLIOptions, binding: ClusterAssignmentBinding, operationUUID: UUID,
        assignmentGenerations: [UUID: Int64], authority: ClusterWorkerRemovalAuthority,
        controlEvidence: ClusterControlDependencyEvidence? = nil,
        authorize: @escaping @Sendable () throws -> Void
    ) async throws -> LifecycleSagaExecutionResult {
        guard options.command == .up, !options.dryRun, options.confirmationPlanSHA256 == binding.nodePlanSHA256,
              let scheduler = environment.lifecycleScheduler else { throw ClusterAssignmentStateError.invalidBinding }
        let store = SQLiteStateStore(configuration: try hostwrightStateStoreConfiguration(
            explicitPath: options.stateDatabasePath, environment: environment
        ))
        let journal = ClusterInitialUpJournal(store: store)
        return try await StateUpgradeService(store: store).withSerializedLifecycleMutation(lockWaitMilliseconds: 30_000) {
            let path = options.manifestPath
            try authorize()
            let assignment = try journal.requireControlAssignment(binding: binding, operation: operationUUID, authority: authority, manifestPath: path)
            let requireCurrent: @Sendable () throws -> Void = {
                try authorize()
                guard try journal.requireControlAssignment(binding: binding, operation: operationUUID, authority: authority, manifestPath: path)
                        == assignment else { throw ClusterAssignmentStateError.staleAssignment }
            }
            let input = ClusterAssignmentPlanningInput(accepted: assignment)
            let local = try ClusterWorkerPlacementPlanner.placement(
                for: input, assignmentGenerations: assignmentGenerations, mode: .up,
                bindMountBaseDirectory: manifestBaseDirectory(for: path), namedVolumeSources: namedVolumeSources
            )
            guard local.scope.remoteGates.isEmpty || controlEvidence != nil else { throw ClusterAssignmentStateError.invalidBinding }
            try controlEvidence?.requireScope(local.scope)
            let initialOptions = previewOptions(options)
            let prepared: (compiled: LifecycleCompiledCommand, preparation: LifecycleCommandPreparation)
            if let saved = try store.operationGroups.latest(groupIdempotencyKey: binding.nodePlanSHA256) {
                let plan = try LifecyclePersistedIntentCodec.decode(saved.intentJSONRedacted)
                guard saved.groupKind == "lifecycle-v1", saved.projectID == plan.projectID,
                      saved.operationID == operationUUID.uuidString.lowercased(),
                      saved.planHash == binding.nodePlanSHA256, saved.fencingToken == binding.fencingToken.uuidString.lowercased(),
                      plan.planSHA256 == binding.nodePlanSHA256, plan.command == .up, plan.clusterScope == local.scope else {
                    throw ClusterAssignmentStateError.conflictingReplay
                }
                if saved.status == .succeeded, saved.checkpoint == "verified" {
                    return LifecycleSagaExecutionResult(
                        status: .alreadySucceeded, operationID: saved.operationID, groupID: saved.id, planSHA256: plan.planSHA256,
                        checkpoint: saved.checkpoint, completedNodeKeys: plan.nodes.map(\.key), recoveryHintRedacted: ""
                    )
                }
                prepared = try restoreAssigned(plan, options: initialOptions, input: input, slice: local.slice)
            } else {
                prepared = try prepare(options: initialOptions, input: input) { preparation in
                    try LifecycleCommandPlanCompiler().compileOffered(
                        options: initialOptions, preparation: preparation, store: store, input: input, assigned: local
                    )
                }
                guard prepared.compiled.plan.planSHA256 == binding.nodePlanSHA256 else { throw ClusterAssignmentStateError.invalidBinding }
                try requireCurrent()
                try journal.stageControlUpIntent(LifecycleSagaExecutor.acceptedWorkerIntent(prepared.compiled.plan),
                    binding: binding, operation: operationUUID, authority: authority, manifestPath: path)
            }

            return try executeControl(prepared, options: options, scheduler: scheduler, assignment: assignment, authority: authority,
                                      down: nil, controlEvidence: controlEvidence, requireCurrent: requireCurrent)
        }
    }

    package func refreshControlGatewayDNS(
        entry: ClusterInitialUpJournal.Entry, authority: ClusterWorkerRemovalAuthority, ready: Set<UUID>,
        authorize: @escaping @Sendable () throws -> Void
    ) async throws {
        let project = entry.projectUUID
        let localNode = authority.controlNodeUUID
        guard let binding = entry.assignments[localNode], let path = entry.options.controlManifestPath,
              entry.outcomes[localNode]?.status == .executed else { return }
        let store = SQLiteStateStore(configuration: try hostwrightStateStoreConfiguration(explicitPath: nil, environment: environment))
        let journal = ClusterInitialUpJournal(store: store)
        try await StateUpgradeService(store: store).withSerializedLifecycleMutation(lockWaitMilliseconds: 250) {
            let requireCurrent: @Sendable () throws -> Void = {
                try authorize()
                guard try journal.load(project: project) == entry,
                      try !journal.hasTeardown(project: project) else { throw ClusterAssignmentStateError.staleAssignment }
            }
            try requireCurrent()
            guard try store.projectDNS.load(projectUUID: project.uuidString.lowercased())?.lifecycleState == .available else { return }
            let assignment = try journal.requireControlAssignment(binding: binding, operation: entry.operationUUID, authority: authority, manifestPath: path)
            guard let group = try store.operationGroups.latest(groupIdempotencyKey: binding.nodePlanSHA256),
                  group.status == .succeeded, group.groupKind == "lifecycle-v1", group.checkpoint == "verified",
                  group.operationID == entry.operationUUID.uuidString.lowercased(), group.planHash == binding.nodePlanSHA256,
                  group.fencingToken == binding.fencingToken.uuidString.lowercased() else { return }
            let plan = try LifecyclePersistedIntentCodec.decode(group.intentJSONRedacted)
            let options = LifecycleCLIOptions(command: .up, manifestPath: path, dryRun: true,
                timeoutSeconds: entry.options.timeoutSeconds, parallelism: entry.options.parallelism)
            let input = ClusterAssignmentPlanningInput(accepted: assignment)
            let placed = try ClusterWorkerPlacementPlanner.placement(for: input, assignmentGenerations: entry.assignments.mapValues(\.generation),
                mode: .up, bindMountBaseDirectory: manifestBaseDirectory(for: path), namedVolumeSources: namedVolumeSources)
            guard plan.command == .up, plan.planSHA256 == group.planHash, plan.clusterScope == placed.scope else {
                throw ClusterAssignmentStateError.staleAssignment
            }
            let (_, preparation) = try restoreAssigned(plan, options: options, input: input, slice: placed.slice)
            let runtime = try LiveProjectDNSRuntimeDriver(adapter: environment.runtimeAdapterForProvider(preparation.providerID))
            let manifest = try ManifestValidator.validated(assignment.inputs.canonicalManifest)
            let placement = try ClusterSupersededStopPlan.placementMap(assignment.inputs, project: project)
            let ingressTargets = try ControlIngressTargets(assignment: assignment, ready: ready)
            let gatewayServices = Set(manifest.services.filter { service in
                service.publishedPorts.contains { $0.protocolName == .tcp && $0.containerPortRange.upperBound >= 1_024 }
            }.map(\.name))
            let readyGateway = ready.intersection(placement.replicas.compactMap { replica -> UUID? in
                guard replica.nodeUUID != localNode, gatewayServices.contains(replica.serviceName) else { return nil }
                return UUID(uuidString: replica.placementID(projectUUID: project))
            })
            let bindings: [ProjectDNSHostAccessBinding]
            if readyGateway.isEmpty {
                bindings = []
            } else {
                let gateway = try await ControlGatewayDNSBindings.currentGateway(preparation: preparation, inventory: runtime.inventory(), store: store)
                bindings = try ControlGatewayDNSBindings.make(manifest: manifest, placement: placement, source: localNode,
                    assignment: binding.assignmentUUID, ready: readyGateway, address: gateway.address, subnet: gateway.subnet)
            }
            let helper = try LiveProjectDNSHelperDriver(environment: environment, stateDatabasePath: store.path)
            try await ProjectDNSLifecycleCoordinator.refresh(
                preparation: preparation, observedState: preparation.observedState, planSHA256: plan.planSHA256,
                store: store, helper: helper, runtime: runtime, gatewayBindings: bindings,
                ingressTargets: ingressTargets, authorize: requireCurrent
            )
        }
    }

    package func previewControlDown(
        options: LifecycleCLIOptions, offer: ClusterAssignmentOffer, operationUUID: UUID,
        assignmentGenerations: [UUID: Int64], predecessor: ClusterAssignmentBinding, previousOperation: UUID,
        scheduleSHA256: String, authority: ClusterWorkerRemovalAuthority
    ) throws -> LifecyclePlan {
        guard options.command == .down || options.command == .stop, options.dryRun, options.confirmationPlanSHA256 == nil,
              offer.projectUUID == predecessor.projectUUID, predecessor.generation < Int64.max,
              offer.generation == predecessor.generation + 1, operationUUID != previousOperation,
              offer.assignmentUUID != predecessor.assignmentUUID, offer.fencingToken != predecessor.fencingToken else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        let store = SQLiteStateStore(configuration: try hostwrightStateStoreConfiguration(
            explicitPath: options.stateDatabasePath, environment: environment
        ))
        let journal = ClusterInitialUpJournal(store: store)
        guard let entry = try journal.teardownBase(project: predecessor.projectUUID, authority: authority),
              entry.inputs == offer.inputs, entry.operationUUID == previousOperation,
              entry.assignments[authority.controlNodeUUID] == predecessor, entry.options.controlManifestPath == options.manifestPath,
              entry.outcomes.values.allSatisfy({ $0.status == .executed }),
              try !journal.hasUnsettledDisruptions(project: predecessor.projectUUID) else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        let manifest = try ManifestValidator.validated(offer.inputs.canonicalManifest)
        let map = try JSONDecoder().decode(ClusterPlacementMap.self, from: Data(offer.inputs.canonicalPlacementMapJSON.utf8))
        let schedule = try ClusterReplicaActionGraph(manifest: manifest, placements: map, controlNodeUUID: authority.controlNodeUUID)
            .downReplicaSchedule()
        guard try schedule.sha256() == scheduleSHA256 else { throw ClusterAssignmentStateError.invalidBinding }
        let input = ClusterAssignmentPlanningInput(controlOffer: offer, operationUUID: operationUUID, authority: authority)
        let assigned = try ClusterWorkerPlacementPlanner.placement(
            for: input, assignmentGenerations: assignmentGenerations, mode: .down,
            down: .init(assignmentUUID: offer.assignmentUUID, previousAssignmentUUID: predecessor.assignmentUUID,
                        previousOperationUUID: previousOperation, scheduleSHA256: scheduleSHA256),
            bindMountBaseDirectory: manifestBaseDirectory(for: options.manifestPath), namedVolumeSources: namedVolumeSources
        )
        let plan = try prepare(options: options, input: input) { preparation in
            try LifecycleCommandPlanCompiler().compileOffered(
                options: options, preparation: preparation, store: store, input: input, assigned: assigned
            )
        }.compiled.plan
        guard try journal.teardownBase(project: predecessor.projectUUID, authority: authority) == entry else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        return plan
    }

    package func executeControlDown(
        options: LifecycleCLIOptions, binding: ClusterAssignmentBinding, operationUUID: UUID,
        assignmentGenerations: [UUID: Int64], down: ClusterControlDownWave, authority: ClusterWorkerRemovalAuthority,
        controlEvidence: ClusterControlDependencyEvidence? = nil,
        authorize: @escaping @Sendable () throws -> Void
    ) async throws -> LifecycleSagaExecutionResult {
        guard options.command == .down || options.command == .stop, !options.dryRun, options.confirmationPlanSHA256 == binding.nodePlanSHA256,
              options.manifestPath == down.manifestPath, let scheduler = environment.lifecycleScheduler else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        let store = SQLiteStateStore(configuration: try hostwrightStateStoreConfiguration(
            explicitPath: options.stateDatabasePath, environment: environment
        ))
        let journal = ClusterInitialUpJournal(store: store)
        return try await StateUpgradeService(store: store).withSerializedLifecycleMutation(lockWaitMilliseconds: 30_000) {
            try authorize()
            let assignment = try down.requireAssignment(journal: journal, binding: binding, operation: operationUUID, authority: authority)
            let requireCurrent: @Sendable () throws -> Void = {
                try authorize()
                guard try down.requireAssignment(journal: journal, binding: binding, operation: operationUUID, authority: authority) == assignment else {
                    throw ClusterAssignmentStateError.staleAssignment
                }
            }
            guard let saved = try store.operationGroups.latest(groupIdempotencyKey: binding.nodePlanSHA256),
                  saved.operationID == operationUUID.uuidString.lowercased(), saved.planHash == binding.nodePlanSHA256,
                  saved.fencingToken == binding.fencingToken.uuidString.lowercased() else { throw ClusterAssignmentStateError.staleAssignment }
            let plan = try LifecyclePersistedIntentCodec.decode(saved.intentJSONRedacted)
            let scope = ClusterLifecyclePlanScope.Down(assignmentUUID: binding.assignmentUUID, previousAssignmentUUID: down.wave.predecessor.assignmentUUID,
                previousOperationUUID: down.previousOperation, scheduleSHA256: try down.schedule.sha256())
            let input = ClusterAssignmentPlanningInput(accepted: assignment)
            let assigned = try ClusterWorkerPlacementPlanner.placement(
                for: input, assignmentGenerations: assignmentGenerations, mode: .down, down: scope,
                bindMountBaseDirectory: manifestBaseDirectory(for: down.manifestPath), namedVolumeSources: namedVolumeSources
            )
            guard plan.command.rawValue == options.command.rawValue, plan.planSHA256 == binding.nodePlanSHA256, plan.clusterScope == assigned.scope,
                  assigned.scope.remoteGates.isEmpty || controlEvidence != nil else { throw ClusterAssignmentStateError.invalidBinding }
            try controlEvidence?.requireScope(assigned.scope)
            let prepared = try restoreAssigned(plan, options: previewOptions(options), input: input, slice: assigned.slice)
            return try executeControl(prepared, options: options, scheduler: scheduler, assignment: assignment, authority: authority,
                                      down: down, controlEvidence: controlEvidence, requireCurrent: requireCurrent)
        }
    }

    func executeControl(
        _ prepared: (compiled: LifecycleCompiledCommand, preparation: LifecycleCommandPreparation),
        options: LifecycleCLIOptions, scheduler: LifecycleSchedulerContext, assignment: ClusterAcceptedAssignment,
        authority: ClusterWorkerRemovalAuthority, down: ClusterControlDownWave?, controlEvidence: ClusterControlDependencyEvidence?,
        controlRemoval: ClusterControlRemoval? = nil, controlStart: ClusterControlStart? = nil,
        requireCurrent: @escaping @Sendable () throws -> Void
    ) throws -> LifecycleSagaExecutionResult {
        var control = environment
        control.lifecycleOperationIdempotencyKeySHA256 = nil
        control.lifecycleScheduler = LifecycleSchedulerContext(subjectID: scheduler.subjectID, authorize: scheduler.authorize, refresh: {
            let snapshot = try scheduler.refresh()
            guard snapshot.capacity.nodeID == assignment.nodeUUID else { throw ClusterAssignmentStateError.invalidAuthority }
            return snapshot
        })
        let inherited = RuntimeActivationAuthority.validator
        return try RuntimeActivationAuthority.$validator.withValue({
            try inherited?()
            try requireCurrent()
            try controlEvidence?.requireCurrent()
        }) {
            try requireCurrent()
            try controlEvidence?.requireCurrent()
            return try LifecycleLiveDriver(environment: control, options: options).execute(
                compiled: prepared.compiled, preparation: prepared.preparation, options: options,
                cluster: ClusterLifecycleExecutionContext(assignment: assignment, authority: .control(authority),
                    requireRecoveryAuthority: requireCurrent, controlDown: down, controlEvidence: controlEvidence,
                    controlRemoval: controlRemoval, controlStart: controlStart)
            )
        }
    }

    package func executeDownOffer(
        options: LifecycleCLIOptions, offer: ClusterAssignmentOffer, operationUUID: UUID,
        assignmentGenerations: [UUID: Int64], previousOperation: UUID, scheduleSHA256: String,
        wave: ClusterAssignedDownWave, authority: ClusterWorkerAssignmentAuthority,
        requireLiveSession: @escaping @Sendable () throws -> Void
    ) async throws -> LifecycleSagaExecutionResult {
        guard options.command == .down || options.command == .stop, !options.dryRun, let confirmation = options.confirmationPlanSHA256,
              let scheduler = environment.lifecycleScheduler else { throw ClusterAssignmentStateError.invalidAuthority }
        let store = SQLiteStateStore(configuration: try hostwrightStateStoreConfiguration(
            explicitPath: options.stateDatabasePath, environment: environment
        ))
        let journal = ClusterWorkerAssignmentJournal(store: store)
        let binding = try offer.confirmed(nodePlanSHA256: confirmation)
        let expectedDown = ClusterLifecyclePlanScope.Down(
            assignmentUUID: offer.assignmentUUID, previousAssignmentUUID: wave.predecessor.assignmentUUID,
            previousOperationUUID: previousOperation, scheduleSHA256: scheduleSHA256
        )
        try requireLiveSession()
        let manifest = try ManifestValidator.validated(offer.inputs.canonicalManifest)
        let placementMap = try JSONDecoder().decode(ClusterPlacementMap.self, from: Data(offer.inputs.canonicalPlacementMapJSON.utf8))
        let schedule = try ClusterReplicaActionGraph(manifest: manifest, placements: placementMap, controlNodeUUID: authority.controlNodeUUID)
            .downReplicaSchedule()
        guard try schedule.sha256() == scheduleSHA256, schedule.waves.indices.contains(wave.index),
              schedule.waves[wave.index].contains(where: { $0.nodeUUID == authority.nodeUUID }) else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        let initialOptions = previewOptions(options)
        let plan: LifecyclePlan
        if try journal.current(project: offer.projectUUID)?.binding == binding {
            guard let saved = try store.operationGroups.latest(groupIdempotencyKey: confirmation) else {
                throw ClusterAssignmentStateError.staleAssignment
            }
            plan = try LifecyclePersistedIntentCodec.decode(saved.intentJSONRedacted)
        } else {
            plan = try previewDown(options: initialOptions, offer: offer, operationUUID: operationUUID,
                                   assignmentGenerations: assignmentGenerations, predecessor: wave.predecessor,
                                   previousOperation: previousOperation, scheduleSHA256: scheduleSHA256, authority: authority)
        }
        guard plan.command.rawValue == options.command.rawValue, plan.planSHA256 == confirmation, plan.clusterScope?.down == expectedDown else {
            throw LifecycleCommandRunnerError.confirmationMismatch(expected: plan.planSHA256, provided: confirmation)
        }
        let intent = try LifecycleSagaExecutor.acceptedWorkerIntent(plan)
        _ = try journal.acceptDown(binding, replacing: wave.predecessor, previousOperation: previousOperation, inputs: offer.inputs,
                                   operationUUID: operationUUID, authority: authority, intent: intent,
                                   kind: options.command == .stop ? .stop : .down, requireLiveSession: requireLiveSession)
        return try await journal.withCurrent(binding, operationUUID: operationUUID, authority: authority) { assignment in
            try requireLiveSession()
            let input = ClusterAssignmentPlanningInput(accepted: assignment)
            let placement = try ClusterWorkerPlacementPlanner.placement(for: input, assignmentGenerations: assignmentGenerations,
                mode: .down, down: expectedDown, namedVolumeSources: namedVolumeSources)
            guard plan.clusterScope == placement.scope else { throw ClusterAssignmentStateError.invalidBinding }
            let (compiled, preparation) = try restoreAssigned(plan, options: initialOptions, input: input, slice: placement.slice)
            let result = try execute(compiled: compiled, preparation: preparation, options: options, scheduler: scheduler, assignment: assignment,
                                     authority: authority, requireCurrent: requireLiveSession, downWave: wave)
            if result.status == .succeeded || result.status == .alreadySucceeded {
                let predecessor = try journal.predecessorForDown(
                    wave.predecessor, operationUUID: previousOperation, successor: assignment, authority: authority,
                    kind: options.command == .stop ? .stop : .down
                )
                try ClusterSecretBindingRepository(store: store).revokeEndedAssignment(
                    predecessor, replacingWith: assignment, requireAuthority: {
                        try requireLiveSession()
                        try authority.requireCurrent(store: store)
                    }, remove: removeWorkerSecret
                )
            }
            return result
        }
    }

    func namedVolumeSources(_ manifest: HostwrightManifest, _ projectUUID: UUID) -> [String: String] {
        StorageLifecycleCoordinator.namedVolumeSources(
            manifest: manifest, projectResourceUUID: projectUUID.uuidString.lowercased(),
            providerRootURL: environment.storageProviderRootURL()
        )
    }

    func previewOptions(_ options: LifecycleCLIOptions) -> LifecycleCLIOptions {
        LifecycleCLIOptions(
            command: options.command, manifestPath: options.manifestPath, serviceNames: options.serviceNames,
            stateDatabasePath: options.stateDatabasePath, dryRun: true,
            runtimeProvider: options.runtimeProvider, timeoutSeconds: options.timeoutSeconds, parallelism: options.parallelism,
            workloadProfileID: options.workloadProfileID, workloadProfileSHA256: options.workloadProfileSHA256
        )
    }

    package func executeAccepted(
        options: LifecycleCLIOptions, binding: ClusterAssignmentBinding, operationUUID: UUID,
        assignmentGenerations: [UUID: Int64], authority: ClusterWorkerAssignmentAuthority, endpointSlice: ClusterServiceEndpointSlice? = nil,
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
            let input = ClusterAssignmentPlanningInput(accepted: assignment)
            let existing = try store.operationGroups.latest(groupIdempotencyKey: binding.nodePlanSHA256)
            guard (options.command != .rm && options.command != .start) || existing != nil else {
                throw ClusterAssignmentStateError.staleAssignment
            }
            let savedPlan = try existing.map { try LifecyclePersistedIntentCodec.decode($0.intentJSONRedacted) }
            let assigned = try ClusterWorkerPlacementPlanner.placement(
                for: input, assignmentGenerations: assignmentGenerations, mode: LifecycleCommandPlanCompiler.assignedMode(options.command),
                imageTrustPolicySHA256: savedPlan?.clusterScope?.imageTrustPolicySHA256, start: savedPlan?.clusterScope?.start,
                endpointSlice: endpointSlice, namedVolumeSources: namedVolumeSources
            )
            if let group = existing, let plan = savedPlan, group.status == .succeeded {
                guard group.operationID == operationUUID.uuidString.lowercased(),
                      group.fencingToken == binding.fencingToken.uuidString.lowercased(),
                      group.planHash == binding.nodePlanSHA256, plan.planSHA256 == binding.nodePlanSHA256,
                      plan.command.rawValue == options.command.rawValue, plan.clusterScope == assigned.scope else {
                    throw ClusterAssignmentStateError.invalidBinding
                }
                return LifecycleSagaExecutionResult(
                    status: .alreadySucceeded, operationID: group.operationID, groupID: group.id,
                    planSHA256: plan.planSHA256, checkpoint: group.checkpoint,
                    completedNodeKeys: plan.nodes.map(\.key), recoveryHintRedacted: ""
                )
            }
            let initialOptions = previewOptions(options)
            let preparation: LifecycleCommandPreparation
            let compiled: LifecycleCompiledCommand
            if [.up, .rm, .start].contains(options.command), let group = existing, let plan = savedPlan {
                guard group.operationID == operationUUID.uuidString.lowercased(), group.planHash == binding.nodePlanSHA256,
                      group.fencingToken == binding.fencingToken.uuidString.lowercased(), plan.planSHA256 == binding.nodePlanSHA256,
                      plan.command.rawValue == options.command.rawValue, plan.clusterScope == assigned.scope else {
                    throw ClusterAssignmentStateError.invalidBinding
                }
                (compiled, preparation) = try restoreAssigned(
                    plan, options: initialOptions, input: input, slice: assigned.slice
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
                    assignmentGenerations: assignmentGenerations, runtimePreparedSlice: true, namedVolumeSources: namedVolumeSources
                )
            }
            return try execute(
                compiled: compiled, preparation: preparation, options: options, scheduler: scheduler,
                assignment: assignment, authority: authority, requireCurrent: requireLiveSession
            )
        }
    }

    package static func resumePersistedProjects(
        store: SQLiteStateStore, after cursor: UUID?, credential: ClusterWorkerMembershipRepository.Credential,
        requireOrdinaryMode: @escaping @Sendable () throws -> Void,
        planner: (String) throws -> ClusterWorkerLifecyclePlanning
    ) async throws -> UUID? {
        try requireOrdinaryMode()
        let journal = ClusterWorkerAssignmentJournal(store: store)
        let projects = try journal.currentProjects(after: cursor)
        for project in projects {
            try Task.checkCancellation()
            try requireOrdinaryMode()
            do {
                guard let assignment = try journal.current(project: project) else { continue }
                let lifecycle = try planner(assignment.binding.nodePlanSHA256)
                if try await lifecycle.resumePersistedUp(
                    accepted: assignment, credential: credential, requireOrdinaryMode: requireOrdinaryMode
                ) != nil { return project }
                if try await ClusterWorkerExitedRestart(store: store, environment: lifecycle.environment).reconcile(
                    project: project, credential: credential, requireOrdinaryMode: requireOrdinaryMode
                ) { return project }
            } catch {
                try Task.checkCancellation()
                try requireOrdinaryMode()
            }
        }
        return projects.count == ClusterWorkerAssignmentJournal.maximumProjectPageSize ? projects.last : nil
    }

    package func resumePersistedUp(
        accepted: ClusterAcceptedAssignment, credential: ClusterWorkerMembershipRepository.Credential,
        requireOrdinaryMode: @escaping @Sendable () throws -> Void
    ) async throws -> LifecycleSagaExecutionResult? {
        guard let scheduler = environment.lifecycleScheduler else {
            throw ClusterAssignmentStateError.invalidAuthority
        }
        let store = SQLiteStateStore(configuration: try hostwrightStateStoreConfiguration(explicitPath: nil, environment: environment))
        let journal = ClusterWorkerAssignmentJournal(store: store)
        let membership = ClusterWorkerMembershipRepository(store: store)
        let requireCurrent: @Sendable () throws -> Void = {
            try Task.checkCancellation()
            try requireOrdinaryMode()
            guard try membership.workerCredential() == credential,
                  Date().timeIntervalSince1970 * 1_000 < Double(credential.expiresAtMilliseconds) else {
                throw ClusterAssignmentStateError.invalidAuthority
            }
        }
        try requireCurrent()
        return try await journal.withPersistedCurrent(accepted) { assignment -> LifecycleSagaExecutionResult? in
            try requireCurrent()
            let binding = assignment.binding
            guard let group = try store.operationGroups.latest(groupIdempotencyKey: binding.nodePlanSHA256),
                  Self.canResumeUp(group) else { return nil }
            let plan = try LifecyclePersistedIntentCodec.decode(group.intentJSONRedacted)
            guard let scope = plan.clusterScope, group.operationID == assignment.clusterOperationUUID.uuidString.lowercased(),
                  group.fencingToken == binding.fencingToken.uuidString.lowercased(), group.planHash == binding.nodePlanSHA256,
                  plan.planSHA256 == group.planHash, plan.command == .up, plan.projectID == group.projectID,
                  plan.projectResourceUUID == binding.projectUUID.uuidString.lowercased(), plan.manifestSHA256 == binding.manifestSHA256,
                  scope.assignmentGeneration == binding.generation, scope.fencingToken == binding.fencingToken,
                  scope.placementMapSHA256 == binding.placementMapSHA256, scope.operationUUID == assignment.clusterOperationUUID,
                  scope.nodeUUID == credential.nodeUUID, assignment.nodeUUID == credential.nodeUUID,
                  assignment.controlNodeUUID == credential.controlNodeUUID else { throw ClusterAssignmentStateError.invalidBinding }
            let authority = try ClusterWorkerAssignmentAuthority(
                clusterUUID: credential.clusterUUID, nodeUUID: credential.nodeUUID, controlNodeUUID: credential.controlNodeUUID,
                caSHA256: credential.authoritySHA256, certificateGeneration: credential.generation, membershipEpoch: credential.membershipEpoch,
                controlRelease: HostwrightIdentity.version, expiresAt: Date(timeIntervalSince1970: Double(credential.expiresAtMilliseconds) / 1_000)
            )
            try journal.requireCurrent(assignment, authority: authority)
            let manifest = try ManifestValidator.validated(assignment.inputs.canonicalManifest)
            let placements = try JSONDecoder().decode(ClusterPlacementMap.self, from: Data(assignment.inputs.canonicalPlacementMapJSON.utf8))
            let slice = try ManifestRuntimeMapper.mapClusterSlice(
                manifest, placements: placements, nodeUUID: assignment.nodeUUID, controlNodeUUID: assignment.controlNodeUUID
            )
            let localServices = Set(slice.replicas.map(\.serviceName))
            guard !manifest.services.contains(where: { localServices.contains($0.name) && !$0.secretEnv.isEmpty }) else { return nil }
            let options = LifecycleCLIOptions(
                command: .up, stateDatabasePath: store.path, confirmationPlanSHA256: binding.nodePlanSHA256, dryRun: false,
                timeoutSeconds: plan.nodes.map(\.timeoutSeconds).max() ?? 60, parallelism: plan.parallelism
            )
            let (compiled, preparation) = try restoreAssigned(
                plan, options: previewOptions(options), input: ClusterAssignmentPlanningInput(accepted: assignment), slice: slice
            )
            try requireCurrent()
            return try execute(
                compiled: compiled, preparation: preparation, options: options, scheduler: scheduler,
                assignment: assignment, authority: authority, requireCurrent: requireCurrent, recovering: true
            )
        }
    }

    private static func canResumeUp(_ group: OperationGroupRecord) -> Bool {
        guard group.groupKind == "lifecycle-v1", group.plannedActionType == LifecycleCommand.up.rawValue,
              let checkpoint = LifecycleMutationCheckpointRecord(checkpoint: group.checkpoint),
              checkpoint.recovery != .safeHold, checkpoint.classification != .terminal else { return false }
        if group.status == .interrupted {
            return checkpoint.classification == .intent || checkpoint.classification == .interruption || checkpoint.classification == .finalizer
        }
        guard group.status == .active, let expiry = group.lockExpiresAt.flatMap(ISO8601DateFormatter().date(from:)) else {
            return false
        }
        return expiry <= Date()
    }

    private func execute(
        compiled: LifecycleCompiledCommand, preparation: LifecycleCommandPreparation, options: LifecycleCLIOptions,
        scheduler: LifecycleSchedulerContext, assignment: ClusterAcceptedAssignment, authority: ClusterWorkerAssignmentAuthority,
        requireCurrent: @escaping @Sendable () throws -> Void, recovering: Bool = false, downWave: ClusterAssignedDownWave? = nil
    ) throws -> LifecycleSagaExecutionResult {
        var worker = environment
        let scopedSecretPlan = [.up, .start, .update].contains(compiled.plan.command)
            && preparation.desiredState.services.contains { $0.environment.contains { $0.secretReference != nil } }
        if scopedSecretPlan {
            guard worker.clusterSecretDeliveryEnabled == true, compiled.plan.command == .up,
                  let storage = worker.clusterWorkerSecretStorage else {
                throw HostwrightDiagnostic(code: .secretDenied, message: "A worker assignment requires verified delivery before resolving secrets.")
            }
            let store = SQLiteStateStore(configuration: try hostwrightStateStoreConfiguration(
                explicitPath: options.stateDatabasePath, environment: environment
            ))
            let resolver: ClusterWorkerBoundSecretResolver
            do {
                resolver = try ClusterWorkerBoundSecretResolver(
                    plan: compiled.plan, assignment: assignment, store: store, storage: storage, requireCurrent: {
                        try requireCurrent()
                        try authority.requireCurrent(store: store)
                    }
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw HostwrightDiagnostic(code: .secretDenied, message: "A worker assignment requires verified delivery before resolving secrets.")
            }
            worker.secretResolver = { resolver }
        }
        let placements = try JSONDecoder().decode(ClusterPlacementMap.self, from: Data(assignment.inputs.canonicalPlacementMapJSON.utf8))
        guard placements.projectUUID == assignment.binding.projectUUID else { throw ClusterAssignmentStateError.invalidBinding }
        let metadata = placements.nodeMetadata?.first { $0.nodeUUID == assignment.nodeUUID }
        worker.lifecycleScheduler = LifecycleSchedulerContext(
            subjectID: scheduler.subjectID, authorize: scheduler.authorize,
            refresh: {
                let snapshot = try scheduler.refresh()
                guard snapshot.capacity.nodeID == assignment.nodeUUID else { throw ClusterAssignmentStateError.invalidAuthority }
                guard let metadata else { return snapshot }
                return LifecycleSchedulerHostSnapshot(
                    capacity: snapshot.capacity, pressure: snapshot.pressure,
                    configDigest: snapshot.configDigest, profileDigest: snapshot.profileDigest,
                    labels: snapshot.labels.merging(metadata.labels) { local, _ in local },
                    taints: snapshot.taints + metadata.taints, nodeMetadataDigest: snapshot.nodeMetadataDigest,
                    observedAt: snapshot.observedAt
                )
            }
        )
        worker.lifecycleOperationIdempotencyKeySHA256 = nil
        let inherited = RuntimeActivationAuthority.validator
        return try RuntimeActivationAuthority.$validator.withValue({
            try inherited?()
            do { try requireCurrent() }
            catch { throw CancellationError() }
        }) {
            try LifecycleLiveDriver(environment: worker, options: options).execute(
                compiled: compiled, preparation: preparation, options: options,
                cluster: ClusterLifecycleExecutionContext(
                    assignment: assignment, authority: .worker(authority), requireRecoveryAuthority: recovering ? requireCurrent : nil,
                    downWave: downWave
                )
            )
        }
    }

    private func removeWorkerSecret(_ bindingUUID: UUID) throws {
        guard let storage = environment.clusterWorkerSecretStorage else { throw ClusterSecretBindingError.missing }
        try storage.remove(bindingUUID)
    }

    func prepare(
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
