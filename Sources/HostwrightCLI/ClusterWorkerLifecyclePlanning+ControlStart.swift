import Foundation
import HostwrightReconciler
import HostwrightState

extension ClusterWorkerLifecyclePlanning {
    package func previewControlStart(
        options: LifecycleCLIOptions, offer: ClusterAssignmentOffer, operationUUID: UUID,
        assignmentGenerations: [UUID: Int64], stopped: ClusterInitialUpJournal.Teardown,
        schedule: ClusterDownReplicaSchedule, authority: ClusterWorkerRemovalAuthority
    ) throws -> LifecyclePlan {
        guard options.command == .start, options.dryRun, options.confirmationPlanSHA256 == nil,
              options.manifestPath == stopped.entry.options.controlManifestPath, stopped.nextWave == schedule.waves.count,
              let predecessor = stopped.entry.assignments[authority.controlNodeUUID], predecessor.projectUUID == offer.projectUUID,
              predecessor.generation < Int64.max, offer.generation == predecessor.generation + 1,
              offer.assignmentUUID != predecessor.assignmentUUID, offer.fencingToken != predecessor.fencingToken,
              operationUUID != stopped.entry.operationUUID, operationUUID != stopped.previousOperationUUID,
              offer.inputs == stopped.entry.inputs else { throw ClusterAssignmentStateError.invalidBinding }
        let store = SQLiteStateStore(configuration: try hostwrightStateStoreConfiguration(
            explicitPath: options.stateDatabasePath, environment: environment
        ))
        let journal = ClusterInitialUpJournal(store: store)
        guard try journal.loadTeardown(project: offer.projectUUID, schedule: schedule, authority: authority, kind: stopped.kind) == stopped else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        let input = ClusterAssignmentPlanningInput(controlOffer: offer, operationUUID: operationUUID, authority: authority)
        let scope = ClusterLifecyclePlanScope.Start(assignmentUUID: offer.assignmentUUID, previousAssignmentUUID: predecessor.assignmentUUID,
            previousOperationUUID: stopped.entry.operationUUID, previousKind: stopped.kind)
        let assigned = try ClusterWorkerPlacementPlanner.placement(
            for: input, assignmentGenerations: assignmentGenerations, mode: .up, start: scope,
            bindMountBaseDirectory: manifestBaseDirectory(for: options.manifestPath), namedVolumeSources: namedVolumeSources
        )
        let plan = try prepare(options: options, input: input) { preparation in
            try Self.requireStoppedReplicas(preparation, slice: assigned.slice)
            return try LifecycleCommandPlanCompiler().compileOffered(
                options: options, preparation: preparation, store: store, input: input, assigned: assigned
            )
        }.compiled.plan
        guard Self.isRetainedStart(plan),
              try journal.loadTeardown(project: offer.projectUUID, schedule: schedule, authority: authority, kind: stopped.kind) == stopped else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        return plan
    }

    package func executeControlStart(
        options: LifecycleCLIOptions, start: ClusterControlStart, authority: ClusterWorkerRemovalAuthority,
        controlEvidence: ClusterControlDependencyEvidence? = nil, authorize: @escaping @Sendable () throws -> Void
    ) async throws -> LifecycleSagaExecutionResult {
        guard options.command == .start, !options.dryRun, options.manifestPath == start.plan.options.controlManifestPath,
              options.timeoutSeconds == start.plan.options.timeoutSeconds, options.parallelism == start.plan.options.parallelism,
              let binding = start.plan.nodes.first(where: { $0.nodeUUID == authority.controlNodeUUID })?.binding,
              options.confirmationPlanSHA256 == binding.nodePlanSHA256, let scheduler = environment.lifecycleScheduler,
              scheduler.subjectID == start.plan.options.subject else { throw ClusterAssignmentStateError.invalidBinding }
        let store = SQLiteStateStore(configuration: try hostwrightStateStoreConfiguration(
            explicitPath: options.stateDatabasePath, environment: environment
        ))
        let journal = ClusterInitialUpJournal(store: store)
        return try await StateUpgradeService(store: store).withSerializedLifecycleMutation(lockWaitMilliseconds: 30_000) {
            try authorize()
            let operation = start.plan.operationUUID
            let assignment = try start.requireAssignment(journal: journal, binding: binding, operation: operation, authority: authority)
            guard let saved = try store.operationGroups.latest(groupIdempotencyKey: binding.nodePlanSHA256),
                  saved.operationID == operation.uuidString.lowercased(), saved.planHash == binding.nodePlanSHA256,
                  saved.fencingToken == binding.fencingToken.uuidString.lowercased() else { throw ClusterAssignmentStateError.staleAssignment }
            let plan = try LifecyclePersistedIntentCodec.decode(saved.intentJSONRedacted)
            let requireCurrent: @Sendable () throws -> Void = {
                try authorize()
                guard try start.requireAssignment(journal: journal, binding: binding, operation: operation, authority: authority) == assignment else {
                    throw ClusterAssignmentStateError.staleAssignment
                }
            }
            let input = ClusterAssignmentPlanningInput(accepted: assignment)
            let generations = Dictionary(uniqueKeysWithValues: start.plan.nodes.map { ($0.nodeUUID, $0.binding.generation) })
            let assigned = try ClusterWorkerPlacementPlanner.placement(
                for: input, assignmentGenerations: generations, mode: .up, start: start.scope(journal: journal, authority: authority),
                bindMountBaseDirectory: manifestBaseDirectory(for: options.manifestPath), namedVolumeSources: namedVolumeSources
            )
            guard plan.command == .start, plan.planSHA256 == binding.nodePlanSHA256, plan.clusterScope == assigned.scope,
                  Self.isRetainedStart(plan),
                  assigned.scope.remoteGates.isEmpty || controlEvidence != nil else { throw ClusterAssignmentStateError.invalidBinding }
            try controlEvidence?.requireScope(assigned.scope)
            let prepared = try restoreAssigned(plan, options: previewOptions(options), input: input, slice: assigned.slice)
            return try executeControl(prepared, options: options, scheduler: scheduler, assignment: assignment, authority: authority,
                                      down: nil, controlEvidence: controlEvidence, controlStart: start, requireCurrent: requireCurrent)
        }
    }

    private static func isRetainedStart(_ plan: LifecyclePlan) -> Bool {
        plan.nodes.contains { $0.action == .start } && plan.nodes.allSatisfy {
            $0.action == .start || $0.action == .verify || $0.action == .runHook
        }
    }
}
