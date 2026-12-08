import Foundation
import HostwrightCore
import HostwrightReconciler
import HostwrightRuntime
import HostwrightState

extension ClusterWorkerLifecyclePlanning {
    static func requireStoppedReplicas(
        _ preparation: LifecycleCommandPreparation, slice: ClusterPlacementSlice
    ) throws {
        let placements = try slice.ownershipPlacements()
        let stopped = Set(preparation.observedState.services.filter {
            $0.lifecycleState == .stopped || $0.lifecycleState == .exited
        }.map(\.identity))
        guard Set(placements.keys).isSubset(of: stopped) else { throw ClusterAssignmentStateError.staleAssignment }
    }

    static func requireCleanupEligibility(_ plan: LifecyclePlan, project: UUID, store: SQLiteStateStore) throws {
        guard let node = plan.clusterScope?.nodeUUID else { throw ClusterAssignmentStateError.invalidAuthority }
        let placementIDs = Set(plan.nodes.compactMap { $0.clusterPlacement?.placementID })
        let owners = try store.ownership.clusterContainers(projectUUID: project, nodeUUID: node)
        guard owners.allSatisfy({ owner in
            owner.cleanupEligible || owner.clusterPlacement.map { !placementIDs.contains($0.placementID) } == true
        }) else {
            throw HostwrightDiagnostic(code: .daemonConflict, message: "An assigned replica is ineligible for cleanup.")
        }
    }

    package func previewControlRemoval(
        options: LifecycleCLIOptions, offer: ClusterAssignmentOffer, operationUUID: UUID,
        assignmentGenerations: [UUID: Int64], down: ClusterInitialUpJournal.Teardown,
        schedule: ClusterDownReplicaSchedule, authority: ClusterWorkerRemovalAuthority, cleanup: Bool = false
    ) throws -> LifecyclePlan {
        guard options.command == .rm, options.dryRun, options.confirmationPlanSHA256 == nil,
              options.manifestPath == down.entry.options.controlManifestPath, down.nextWave == schedule.waves.count,
              let predecessor = down.entry.assignments[authority.controlNodeUUID], predecessor.projectUUID == offer.projectUUID,
              predecessor.generation < Int64.max, offer.generation == predecessor.generation + 1,
              offer.assignmentUUID != predecessor.assignmentUUID, offer.fencingToken != predecessor.fencingToken,
              operationUUID != down.entry.operationUUID, offer.inputs == down.entry.inputs else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        let store = SQLiteStateStore(configuration: try hostwrightStateStoreConfiguration(
            explicitPath: options.stateDatabasePath, environment: environment
        ))
        let journal = ClusterInitialUpJournal(store: store)
        guard try journal.loadTeardown(project: offer.projectUUID, schedule: schedule, authority: authority) == down else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        let input = ClusterAssignmentPlanningInput(controlOffer: offer, operationUUID: operationUUID, authority: authority)
        let assigned = try ClusterWorkerPlacementPlanner.placement(
            for: input, assignmentGenerations: assignmentGenerations, mode: .remove,
            bindMountBaseDirectory: manifestBaseDirectory(for: options.manifestPath), namedVolumeSources: namedVolumeSources
        )
        let plan = try prepare(options: options, input: input) { preparation in
            try Self.requireStoppedReplicas(preparation, slice: assigned.slice)
            return try LifecycleCommandPlanCompiler().compileOffered(
                options: options, preparation: preparation, store: store, input: input, assigned: assigned
            )
        }.compiled.plan
        guard !plan.nodes.isEmpty, plan.nodes.allSatisfy({ $0.action == .delete }),
              try journal.loadTeardown(project: offer.projectUUID, schedule: schedule, authority: authority) == down else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        if cleanup { try Self.requireCleanupEligibility(plan, project: offer.projectUUID, store: store) }
        return plan
    }

    package func executeControlRemoval(
        options: LifecycleCLIOptions, removal: ClusterControlRemoval, authority: ClusterWorkerRemovalAuthority,
        controlEvidence: ClusterControlDependencyEvidence? = nil, authorize: @escaping @Sendable () throws -> Void
    ) async throws -> LifecycleSagaExecutionResult {
        guard options.command == .rm, !options.dryRun, options.manifestPath == removal.plan.options.controlManifestPath,
              options.timeoutSeconds == removal.plan.options.timeoutSeconds, options.parallelism == removal.plan.options.parallelism,
              let binding = removal.plan.nodes.first(where: { $0.nodeUUID == authority.controlNodeUUID })?.binding,
              options.confirmationPlanSHA256 == binding.nodePlanSHA256, let scheduler = environment.lifecycleScheduler,
              scheduler.subjectID == removal.plan.options.subject else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        let store = SQLiteStateStore(configuration: try hostwrightStateStoreConfiguration(
            explicitPath: options.stateDatabasePath, environment: environment
        ))
        let journal = ClusterInitialUpJournal(store: store)
        return try await StateUpgradeService(store: store).withSerializedLifecycleMutation(lockWaitMilliseconds: 30_000) {
            try authorize()
            let operation = removal.plan.operationUUID
            let assignment = try removal.requireAssignment(journal: journal, binding: binding, operation: operation, authority: authority)
            guard let saved = try store.operationGroups.latest(groupIdempotencyKey: binding.nodePlanSHA256),
                  saved.operationID == operation.uuidString.lowercased(), saved.planHash == binding.nodePlanSHA256,
                  saved.fencingToken == binding.fencingToken.uuidString.lowercased() else { throw ClusterAssignmentStateError.staleAssignment }
            let plan = try LifecyclePersistedIntentCodec.decode(saved.intentJSONRedacted)
            let requireCurrent: @Sendable () throws -> Void = {
                try authorize()
                if removal.plan.purpose == .cleanup {
                    try Self.requireCleanupEligibility(plan, project: binding.projectUUID, store: store)
                }
                guard try removal.requireAssignment(journal: journal, binding: binding, operation: operation, authority: authority) == assignment else {
                    throw ClusterAssignmentStateError.staleAssignment
                }
            }
            let input = ClusterAssignmentPlanningInput(accepted: assignment)
            let generations = Dictionary(uniqueKeysWithValues: removal.plan.nodes.map { ($0.nodeUUID, $0.binding.generation) })
            let assigned = try ClusterWorkerPlacementPlanner.placement(
                for: input, assignmentGenerations: generations, mode: .remove,
                bindMountBaseDirectory: manifestBaseDirectory(for: options.manifestPath), namedVolumeSources: namedVolumeSources
            )
            guard plan.command == .remove, plan.planSHA256 == binding.nodePlanSHA256, plan.clusterScope == assigned.scope,
                  !plan.nodes.isEmpty, plan.nodes.allSatisfy({ $0.action == .delete }),
                  assigned.scope.remoteGates.isEmpty || controlEvidence != nil else {
                throw ClusterAssignmentStateError.invalidBinding
            }
            try controlEvidence?.requireScope(assigned.scope)
            let prepared = try restoreAssigned(plan, options: previewOptions(options), input: input, slice: assigned.slice)
            return try executeControl(prepared, options: options, scheduler: scheduler, assignment: assignment, authority: authority,
                                      down: nil, controlEvidence: controlEvidence, controlRemoval: removal, requireCurrent: requireCurrent)
        }
    }
}
