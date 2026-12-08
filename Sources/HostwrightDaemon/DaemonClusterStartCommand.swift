import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightControlPlane
import HostwrightCore
import HostwrightManifest
import HostwrightReconciler
import HostwrightState
import Synchronization

final class DaemonClusterStartCommand: Sendable {
    private typealias Plan = ClusterInitialUpJournal.RetainedStartPlan

    private struct Approval: Sendable {
        let plan: Plan
        let controlIntent: OperationGroupRecord?
        let expires: ContinuousClock.Instant
    }

    private struct Output: Encodable {
        let clusterPlanSHA256: String
        let operationUUID: UUID
        let projectUUID: UUID
        let nodePlans: [ClusterNodePlanReference]
        let completedNodes: [UUID]
        let retryArguments: [String]
    }

    private let store: SQLiteStateStore
    private let dispatch: DaemonClusterWorkerLifecycleDispatch
    private let journal: ClusterInitialUpJournal
    private let authorization: DaemonClusterInitialUpAuthorization?
    private let controlEnvironment: (@Sendable (String) -> CLIEnvironment)?
    private let controlReadiness: ClusterAssignedLiveReadiness
    private let approvals = Mutex<[String: Approval]>([:])
    private static let confirmationMismatch = HostwrightDiagnostic(code: .confirmationMismatch,
        message: "The confirmed cluster Start no longer matches the requested plan. Use the original retry arguments or preview Start again.")

    init(store: SQLiteStateStore, dispatch: DaemonClusterWorkerLifecycleDispatch,
         authorization: DaemonClusterInitialUpAuthorization?, controlEnvironment: (@Sendable (String) -> CLIEnvironment)?) {
        self.store = store
        self.dispatch = dispatch
        self.authorization = authorization
        self.controlEnvironment = controlEnvironment
        journal = ClusterInitialUpJournal(store: store)
        controlReadiness = ClusterAssignedLiveReadiness(store: store)
    }

    func run(_ options: LifecycleCLIOptions, text: String, subject: String, caller: ClusterLifecycleCaller?) async throws -> CLIRunResult {
        let manifest = try ManifestValidator.validated(text)
        guard options.command == .start, options.cluster, options.serviceNames.isEmpty, options.stateDatabasePath == nil,
              options.runtimeProvider == .automatic, options.workloadProfileID == nil, options.workloadProfileSHA256 == nil,
              options.operationIdempotencyKeySHA256 == nil, options.dryRun == (options.confirmationPlanSHA256 == nil),
              (1...300).contains(options.timeoutSeconds), (1...32).contains(options.parallelism),
              let authority = try dispatch.repository.controlAuthority(), let authorization,
              let name = manifest.project,
              let project = UUID(uuidString: HostwrightResourceUUID.legacy(kind: "project", identifier: "project-\(name)")) else {
            throw HostwrightDiagnostic(code: .daemonInvalid, message: "Cluster Start requires a complete manifest and initialized control membership.")
        }
        let fence = try authorization.startFence(options, project: project, caller: caller)
        guard fence.subject == subject else { throw ClusterAssignmentStateError.invalidAuthority }
        let authorize: @Sendable () throws -> Void = {
            try Task.checkCancellation()
            try fence.validate()
        }
        try authorize()
        guard try !journal.hasActiveRestart(project: project, authority: authority) else { throw ClusterAssignmentStateError.conflictingReplay }
        guard let previous = try journal.load(project: project), previous.options.matches(authority),
              try ManifestCanonicalEncoder.encode(manifest) == previous.inputs.canonicalManifest else { throw ClusterAssignmentStateError.staleAssignment }
        let placements = try ClusterSupersededStopPlan.placementMap(previous.inputs, project: project)
        let graph = try ClusterReplicaActionGraph(manifest: manifest, placements: placements, controlNodeUUID: authority.controlNodeUUID)
        let schedule = try graph.downReplicaSchedule()
        let stopped = try journal.loadTeardown(project: project, schedule: schedule, authority: authority, kind: .stop)
            ?? journal.loadTeardown(project: project, schedule: schedule, authority: authority)
        guard let stopped, stopped.nextWave == schedule.waves.count,
              try daemonClusterControlManifestMatches(stopped.entry.options.controlManifestPath, options: options, caller: caller) else {
            throw HostwrightDiagnostic(code: .daemonConflict, message: "Complete a confirmed cluster Stop or Down before starting retained replicas.")
        }
        let requested: @Sendable ([String: ClusterDelegatedImageTrustBundle]?) -> ClusterInitialUpJournal.Options = { trust in
            .init(authority: authority, subject: subject, timeoutSeconds: options.timeoutSeconds,
                parallelism: options.parallelism, delegatedImageTrust: trust, controlManifestPath: stopped.entry.options.controlManifestPath)
        }
        if let digest = options.confirmationPlanSHA256 {
            return try await StateUpgradeService(store: store).withSerializedLifecycleMutation(lockWaitMilliseconds: 30_000) {
                try authorize()
                guard try !journal.hasActiveRestart(project: project, authority: authority) else {
                    throw ClusterAssignmentStateError.conflictingReplay
                }
                var saved: ClusterInitialUpJournal.RetainedStart
                if let existing = try journal.loadRetainedStart(project: project, after: stopped.entry.operationUUID, schedule: schedule, authority: authority) {
                    saved = existing
                } else {
                    guard let approval = approvals.withLock({ $0[digest] }), approval.expires > .now,
                          approval.plan.options == requested(approval.plan.options.delegatedImageTrust), approval.plan.operatorGeneration == fence.generation,
                          approval.plan.teardownOperationUUID == stopped.entry.operationUUID else { throw Self.confirmationMismatch }
                    for node in approval.plan.nodes where node.serverSHA256 != nil {
                        let link = try dispatch.currentLink(node: node.nodeUUID, authority: authority)
                        guard link.session.worker.certificateSHA256 == node.serverSHA256 else { throw ClusterAssignmentStateError.invalidAuthority }
                    }
                    try authorize()
                    saved = try journal.beginRetainedStart(approval.plan, confirmation: digest, schedule: schedule,
                        authority: authority, controlIntent: approval.controlIntent)
                    _ = approvals.withLock { $0.removeValue(forKey: digest) }
                }
                guard saved.plan.options == requested(saved.plan.options.delegatedImageTrust), saved.plan.operatorGeneration == fence.generation,
                      try saved.plan.sha256() == digest else { throw Self.confirmationMismatch }
                saved = try await resume(saved, stopped: stopped, schedule: schedule, graph: graph, authority: authority, authorize: authorize)
                return try render(saved.plan, completed: saved.completedNodes, options: options)
            }
        }
        if let saved = try journal.loadRetainedStart(project: project, after: stopped.entry.operationUUID, schedule: schedule, authority: authority) {
            guard saved.plan.options == requested(saved.plan.options.delegatedImageTrust), saved.plan.operatorGeneration == fence.generation else {
                throw Self.confirmationMismatch
            }
            return try render(saved.plan, completed: saved.completedNodes, options: options)
        }
        let approval = try await prepare(stopped, manifest: manifest, graph: graph, options: requested(nil), operatorGeneration: fence.generation,
            schedule: schedule, authority: authority, authorize: authorize)
        let digest = try approval.plan.sha256()
        try approvals.withLock { pending in
            pending = pending.filter { $0.value.expires > .now }
            guard pending.count < 64 || pending[digest] != nil else { throw ClusterAssignmentStateError.conflictingReplay }
            pending[digest] = approval
        }
        return try render(approval.plan, completed: [], options: options)
    }

    func resumeRestartStart(
        _ restart: ClusterInitialUpJournal.RestartPlan, stopped: ClusterInitialUpJournal.Teardown, manifest: HostwrightManifest,
        graph: ClusterReplicaActionGraph, schedule: ClusterDownReplicaSchedule, authority: ClusterWorkerRemovalAuthority,
        authorize: @escaping @Sendable () throws -> Void
    ) async throws -> ClusterInitialUpJournal.RetainedStart {
        let saved: ClusterInitialUpJournal.RetainedStart
        if let existing = try journal.loadRetainedStart(project: restart.projectUUID, after: restart.stopOperationUUID,
            schedule: schedule, authority: authority) {
            guard existing.plan.operationUUID == restart.startOperationUUID else { throw ClusterAssignmentStateError.staleAssignment }
            saved = existing
        } else {
            let approval = try await prepare(stopped, manifest: manifest, graph: graph, options: restart.options,
                operatorGeneration: restart.operatorGeneration, schedule: schedule, authority: authority,
                restart: restart, authorize: authorize)
            try authorize()
            saved = try journal.beginRetainedStart(approval.plan, confirmation: approval.plan.sha256(), schedule: schedule, authority: authority,
                controlIntent: approval.controlIntent, restartOperation: restart.operationUUID)
        }
        return try await resume(saved, stopped: stopped, schedule: schedule, graph: graph, authority: authority, authorize: authorize)
    }

    private func prepare(
        _ stopped: ClusterInitialUpJournal.Teardown, manifest: HostwrightManifest, graph: ClusterReplicaActionGraph,
        options: ClusterInitialUpJournal.Options, operatorGeneration: Int,
        schedule: ClusterDownReplicaSchedule, authority: ClusterWorkerRemovalAuthority, restart: ClusterInitialUpJournal.RestartPlan? = nil,
        authorize: @escaping @Sendable () throws -> Void
    ) async throws -> Approval {
        let encodedOptions = try ControlPlaneCanonicalJSON.encode(options).base64EncodedString()
        let operation = try restart?.startOperationUUID ?? stableID(kind: "cluster-start-operation",
            seed: "\(stopped.entry.operationUUID):\(stopped.entry.planSHA256):\(operatorGeneration):\(encodedOptions)")
        let offers = try stopped.entry.assignments.mapValues { prior in
            guard prior.generation < Int64.max else { throw ClusterAssignmentStateError.invalidBinding }
            let seed = "\(operation):\(prior.assignmentUUID)"
            return try ClusterAssignmentOffer(assignmentUUID: stableID(kind: "cluster-start-assignment", seed: seed),
                projectUUID: prior.projectUUID, generation: prior.generation + 1,
                fencingToken: stableID(kind: "cluster-start-fence", seed: seed), inputs: stopped.entry.inputs)
        }
        let generations = offers.mapValues(\.generation)
        let remoteOffers = offers.filter { $0.key != authority.controlNodeUUID }
        let trust: [String: ClusterDelegatedImageTrustBundle]?
        if manifest.imageTrust != nil, !remoteOffers.isEmpty {
            let services = Dictionary(grouping: graph.replicas.filter { remoteOffers[$0.nodeUUID] != nil }, by: \.nodeUUID)
                .mapValues { Set($0.map(\.serviceName)) }
            let delegated = try ClusterWorkerImageTrust.delegate(manifest: manifest, servicesByNode: services, offers: remoteOffers,
                control: authority.controlNodeUUID, operation: operation, store: store)
            trust = Dictionary(uniqueKeysWithValues: delegated.map { ($0.key.uuidString.lowercased(), $0.value) })
        } else {
            trust = nil
        }
        let planOptions = ClusterInitialUpJournal.Options(authority: authority, subject: options.subject, timeoutSeconds: options.timeoutSeconds,
            parallelism: options.parallelism, delegatedImageTrust: trust, controlManifestPath: options.controlManifestPath)
        var nodes: [Plan.Node] = []
        var intent: OperationGroupRecord?
        for (node, offer) in offers.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            try authorize()
            if node == authority.controlNodeUUID {
                guard let controlEnvironment else { throw ClusterAssignmentStateError.invalidAuthority }
                let planner = ClusterWorkerLifecyclePlanning(environment: controlEnvironment(options.subject))
                let plan = try planner.previewControlStart(options: controlOptions(options), offer: offer, operationUUID: operation,
                    assignmentGenerations: generations, stopped: stopped, schedule: schedule, authority: authority)
                nodes.append(.init(nodeUUID: node, binding: try offer.confirmed(nodePlanSHA256: plan.planSHA256), serverSHA256: nil))
                intent = try LifecycleSagaExecutor.acceptedWorkerIntent(plan)
            } else {
                let link = try dispatch.currentLink(node: node, authority: authority)
                if let restart,
                   restart.stoppedNodes.first(where: { $0.nodeUUID == node })?.serverSHA256 != link.session.worker.certificateSHA256 {
                    throw ClusterAssignmentStateError.invalidAuthority
                }
                let slice = try request(node, offer: offer, operation: operation, options: planOptions, generations: generations, stopped: stopped)
                let hash = try await dispatch.planRemoteSlice(slice, on: link, authority: authority, subject: options.subject,
                    timeout: .seconds(options.timeoutSeconds), authorize: authorize)
                guard try dispatch.currentLink(node: node, authority: authority).id == link.id else { throw ClusterAssignmentStateError.invalidAuthority }
                nodes.append(.init(nodeUUID: node, binding: try offer.confirmed(nodePlanSHA256: hash), serverSHA256: link.session.worker.certificateSHA256))
            }
        }
        try authorize()
        guard try journal.loadTeardown(project: stopped.entry.projectUUID, schedule: schedule, authority: authority, kind: stopped.kind) == stopped else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        let plan = Plan(projectUUID: stopped.entry.projectUUID, operationUUID: operation, previousOperationUUID: stopped.previousOperationUUID,
            teardownOperationUUID: stopped.entry.operationUUID, teardownKind: stopped.kind, teardownPlanSHA256: stopped.entry.planSHA256,
            teardownScheduleSHA256: try schedule.sha256(), options: planOptions, operatorGeneration: operatorGeneration, nodes: nodes)
        return Approval(plan: plan, controlIntent: intent, expires: .now + .seconds(600))
    }

    private func stableID(kind: String, seed: String) throws -> UUID {
        guard let identifier = UUID(uuidString: HostwrightResourceUUID.legacy(kind: kind, identifier: seed)) else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        return identifier
    }

    private func resume(
        _ saved: ClusterInitialUpJournal.RetainedStart, stopped: ClusterInitialUpJournal.Teardown, schedule: ClusterDownReplicaSchedule,
        graph: ClusterReplicaActionGraph, authority: ClusterWorkerRemovalAuthority, authorize: @escaping @Sendable () throws -> Void
    ) async throws -> ClusterInitialUpJournal.RetainedStart {
        let plan = saved.plan
        let start = ClusterControlStart(plan: plan, schedule: schedule)
        let generations = Dictionary(uniqueKeysWithValues: plan.nodes.map { ($0.nodeUUID, $0.binding.generation) })
        let requests = try plan.nodes.map { node in
            let binding = node.binding
            let offer = try ClusterAssignmentOffer(assignmentUUID: binding.assignmentUUID, projectUUID: binding.projectUUID,
                generation: binding.generation, fencingToken: binding.fencingToken, inputs: saved.inputs)
            return try request(node.nodeUUID, offer: offer, operation: plan.operationUUID, options: plan.options, generations: generations, stopped: stopped)
        }
        let execution = try dispatch.restoreRetainedStart(requests: requests, plan: plan, graph: graph, authority: authority)
        let requireCurrent: @Sendable () throws -> Void = { [journal] in
            try authorize()
            guard try journal.loadRetainedStart(project: plan.projectUUID, after: plan.teardownOperationUUID, schedule: schedule, authority: authority)?.plan == plan else {
                throw ClusterAssignmentStateError.staleAssignment
            }
        }
        let control: DaemonClusterWorkerLifecycleDispatch.ControlCallbacks?
        if plan.options.controlManifestPath != nil {
            guard let controlEnvironment else { throw ClusterAssignmentStateError.invalidAuthority }
            let environment = controlEnvironment(plan.options.subject)
            let planner = ClusterWorkerLifecyclePlanning(environment: environment)
            let collector = ClusterAssignedReadinessCollection(store: store, runtime: environment.runtimeAdapterForProvider,
                allowRecordingInventory: environment.clusterWorkerResetRuntimeMode.allowsRecordingInventory,
                probe: { [controlReadiness] in try await controlReadiness.sample($0) })
            control = .init(collect: { targets, binding, _ in
                try await collector.collectControlStart(targets, binding: binding, start: start, authority: authority, authorize: requireCurrent)
            }, execute: { [self] request, binding, evidence in
                let result = try await planner.executeControlStart(options: controlOptions(plan.options, confirmation: binding.nodePlanSHA256),
                    start: start, authority: authority, controlEvidence: evidence, authorize: requireCurrent)
                return try DaemonWorkerLifecycleExecution.sliceResult(result, operation: request.operationUUID, store: store)
            })
        } else {
            control = nil
        }
        var progress = saved
        let byNode = Dictionary(uniqueKeysWithValues: plan.nodes.map { ($0.nodeUUID, $0) })
        _ = try await dispatch.execute(execution, confirmation: execution.commitment.clusterPlanSHA256, completed: saved.completedNodes,
            subject: plan.options.subject, requireAuthorization: requireCurrent, control: control) { outcome in
            guard let result = outcome.result, result.status == .succeeded || result.status == .alreadySucceeded,
                  !progress.completedNodes.contains(outcome.nodeUUID), let node = byNode[outcome.nodeUUID] else { return }
            progress = try journal.recordRetainedStartReceipt(plan, node: node, schedule: schedule, authority: authority,
                latencyMilliseconds: outcome.latencyMilliseconds)
        }
        return progress
    }

    private func request(
        _ node: UUID, offer: ClusterAssignmentOffer, operation: UUID, options: ClusterInitialUpJournal.Options,
        generations: [UUID: Int64], stopped: ClusterInitialUpJournal.Teardown
    ) throws -> ClusterWorkerPlanSliceRequest {
        guard let predecessor = stopped.entry.assignments[node] else { throw ClusterAssignmentStateError.staleAssignment }
        return try .init(targetNodeUUID: node, operationUUID: operation, offer: offer, command: .start,
            timeoutSeconds: options.timeoutSeconds, parallelism: options.parallelism, assignmentGenerations: generations,
            imageTrust: options.delegatedImageTrust?[node.uuidString.lowercased()],
            start: .init(predecessor: predecessor, previousOperationUUID: stopped.entry.operationUUID, previousKind: stopped.kind))
    }

    private func controlOptions(_ options: ClusterInitialUpJournal.Options, confirmation: String? = nil) throws -> LifecycleCLIOptions {
        guard let path = options.controlManifestPath else { throw ClusterAssignmentStateError.invalidBinding }
        return .init(command: .start, manifestPath: path, confirmationPlanSHA256: confirmation, dryRun: confirmation == nil,
            timeoutSeconds: options.timeoutSeconds, parallelism: options.parallelism)
    }

    private func render(_ plan: Plan, completed: Set<UUID>, options: LifecycleCLIOptions) throws -> CLIRunResult {
        let digest = try plan.sha256()
        let references = try plan.nodes.map {
            try ClusterNodePlanReference(nodeUUID: $0.nodeUUID, assignmentGeneration: $0.binding.generation, nodePlanSHA256: $0.binding.nodePlanSHA256)
        }
        let retry = ["start", options.manifestPath, "--cluster", "--confirm-plan", digest,
            "--timeout", String(options.timeoutSeconds), "--parallelism", String(options.parallelism)]
        let output = Output(clusterPlanSHA256: digest, operationUUID: plan.operationUUID, projectUUID: plan.projectUUID,
            nodePlans: references, completedNodes: plan.nodes.map(\.nodeUUID).filter { completed.contains($0) }, retryArguments: retry)
        let text = if options.output == .json {
            String(decoding: try ControlPlaneCanonicalJSON.encode(output), as: UTF8.self) + "\n"
        } else {
            "Cluster Start plan \(digest)\n\(completed.count)/\(plan.nodes.count) nodes verified\n"
        }
        return CLIRunResult(standardOutput: text, exitCode: (options.dryRun || completed.count == plan.nodes.count
            ? CLIExitCode.success : CLIExitCode.partialFailure).rawValue)
    }
}
