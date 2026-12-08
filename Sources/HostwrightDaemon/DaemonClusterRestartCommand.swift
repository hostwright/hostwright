import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightControlPlane
import HostwrightCore
import HostwrightManifest
import HostwrightReconciler
import HostwrightState
import Synchronization

final class DaemonClusterRestartCommand: Sendable {
    private typealias Plan = ClusterInitialUpJournal.RestartPlan

    private struct Approval: Sendable {
        let plan: Plan
        let controlIntent: OperationGroupRecord?
        let expires: ContinuousClock.Instant
    }

    private struct Output: Encodable {
        let clusterPlanSHA256: String
        let projectUUID: UUID
        let operationUUID: UUID
        let stopOperationUUID: UUID
        let startOperationUUID: UUID
        let phase: String
        let retryArguments: [String]
    }

    private let store: SQLiteStateStore
    private let journal: ClusterInitialUpJournal
    private let dispatch: DaemonClusterWorkerLifecycleDispatch
    private let authorization: DaemonClusterInitialUpAuthorization?
    private let teardown: DaemonClusterDownCommand
    private let starting: DaemonClusterStartCommand
    private let approvals = Mutex<[String: Approval]>([:])
    private static let confirmationMismatch = HostwrightDiagnostic(code: .confirmationMismatch,
        message: "Use the confirmed cluster Restart arguments or preview the current assignment again.")

    init(store: SQLiteStateStore, dispatch: DaemonClusterWorkerLifecycleDispatch, authorization: DaemonClusterInitialUpAuthorization?,
         teardown: DaemonClusterDownCommand, starting: DaemonClusterStartCommand) {
        self.store = store
        journal = ClusterInitialUpJournal(store: store)
        self.dispatch = dispatch
        self.authorization = authorization
        self.teardown = teardown
        self.starting = starting
    }

    func run(_ options: LifecycleCLIOptions, text: String, subject: String, caller: ClusterLifecycleCaller?) async throws -> CLIRunResult {
        let manifest = try ManifestValidator.validated(text)
        guard options.command == .restart, options.cluster, options.serviceNames.isEmpty, options.stateDatabasePath == nil,
              options.runtimeProvider == .automatic, options.workloadProfileID == nil, options.workloadProfileSHA256 == nil,
              options.operationIdempotencyKeySHA256 == nil, options.dryRun == (options.confirmationPlanSHA256 == nil),
              (1...300).contains(options.timeoutSeconds), (1...32).contains(options.parallelism),
              let authority = try dispatch.repository.controlAuthority(), let authorization,
              let name = manifest.project,
              let project = UUID(uuidString: HostwrightResourceUUID.legacy(kind: "project", identifier: "project-\(name)")) else {
            throw HostwrightDiagnostic(code: .daemonInvalid, message: "Cluster Restart requires a complete manifest and initialized control membership.")
        }
        let fence = try authorization.restartFence(options, project: project, caller: caller)
        guard fence.subject == subject else { throw ClusterAssignmentStateError.invalidAuthority }
        let authorize: @Sendable () throws -> Void = { try Task.checkCancellation(); try fence.validate() }
        try authorize()
        guard let initial = try journal.load(project: project), initial.options.matches(authority),
              try ManifestCanonicalEncoder.encode(manifest) == initial.inputs.canonicalManifest,
              try daemonClusterControlManifestMatches(initial.options.controlManifestPath, options: options, caller: caller) else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        let placement = try ClusterSupersededStopPlan.placementMap(initial.inputs, project: project)
        let graph = try ClusterReplicaActionGraph(manifest: manifest, placements: placement, controlNodeUUID: authority.controlNodeUUID)
        let schedule = try graph.downReplicaSchedule()
        let requested = ClusterInitialUpJournal.Options(authority: authority, subject: subject, timeoutSeconds: options.timeoutSeconds,
            parallelism: options.parallelism, controlManifestPath: initial.options.controlManifestPath)
        if let digest = options.confirmationPlanSHA256 {
            return try await StateUpgradeService(store: store).withSerializedLifecycleMutation(lockWaitMilliseconds: 30_000) {
                try authorize()
                let plan: Plan
                if let saved = try journal.loadRestart(project: project, confirmation: digest, authority: authority) {
                    guard saved.plan.options == requested, saved.plan.operatorGeneration == fence.generation else { throw Self.confirmationMismatch }
                    if saved.completed { return try render(saved.plan, phase: "completed", options: options) }
                    plan = saved.plan
                } else {
                    guard let approved = approvals.withLock({ $0[digest] }), approved.expires > .now,
                          approved.plan.options == requested, approved.plan.operatorGeneration == fence.generation,
                          let previous = try journal.teardownBase(project: project, authority: authority),
                          previous.operationUUID == approved.plan.previousOperationUUID else { throw Self.confirmationMismatch }
                    let selected = approved.plan
                    let leaves = Dictionary(uniqueKeysWithValues: selected.stoppedNodes.compactMap { node in
                        node.serverSHA256.map { (node.nodeUUID, $0) }
                    })
                    for (node, leaf) in leaves {
                        let link = try dispatch.currentLink(node: node, authority: authority)
                        guard link.session.worker.certificateSHA256 == leaf else { throw ClusterAssignmentStateError.invalidAuthority }
                    }
                    try authorize()
                    _ = try journal.beginTeardown(operation: selected.stopOperationUUID, previous: previous, planSHA256: selected.stopPlanSHA256,
                        options: requested, assignments: Dictionary(uniqueKeysWithValues: selected.stoppedNodes.map { ($0.nodeUUID, $0.binding) }),
                        leaves: leaves, schedule: schedule, authority: authority, operatorGeneration: fence.generation,
                        controlIntent: approved.controlIntent, kind: .stop, restart: (selected, digest))
                    _ = approvals.withLock { $0.removeValue(forKey: digest) }
                    plan = selected
                }
                let stopped = try await teardown.resumeRestartStop(plan, graph: graph, schedule: schedule, authority: authority, authorize: authorize)
                guard stopped.nextWave == schedule.waves.count else { return try render(plan, phase: "stopping", options: options) }
                let started: ClusterInitialUpJournal.RetainedStart
                do {
                    started = try await starting.resumeRestartStart(plan, stopped: stopped, manifest: manifest, graph: graph, schedule: schedule,
                        authority: authority, authorize: authorize)
                } catch DaemonClusterWorkerLifecycleDispatch.DispatchError.workerUnavailable, ClusterQUICLinkError.timedOut, ClusterQUICLinkError.closed {
                    try authorize()
                    return try render(plan, phase: "starting", options: options)
                }
                guard started.completedNodes.count == plan.stoppedNodes.count else { return try render(plan, phase: "starting", options: options) }
                try authorize()
                _ = try journal.finishRestart(plan, authority: authority)
                return try render(plan, phase: "completed", options: options)
            }
        }
        guard try !journal.hasActiveRestart(project: project, authority: authority),
              let previous = try journal.teardownBase(project: project, authority: authority),
              previous.outcomes.values.allSatisfy({ $0.status == .executed }),
              try !journal.hasUnsettledDisruptions(project: project) else { throw ClusterAssignmentStateError.staleAssignment }
        let (plan, intent) = try await teardown.prepareRestart(previous: previous, graph: graph, schedule: schedule, authority: authority,
            requested: requested, generation: fence.generation, authorize: authorize)
        let digest = try plan.sha256()
        try approvals.withLock { pending in
            pending = pending.filter { $0.value.expires > .now }
            guard pending.count < 64 || pending[digest] != nil else { throw ClusterAssignmentStateError.conflictingReplay }
            pending[digest] = Approval(plan: plan, controlIntent: intent, expires: .now + .seconds(600))
        }
        return try render(plan, phase: "planned", options: options)
    }

    private func render(_ plan: Plan, phase: String, options: LifecycleCLIOptions) throws -> CLIRunResult {
        let digest = try plan.sha256()
        let retry = ["restart", options.manifestPath, "--cluster", "--confirm-plan", digest,
            "--timeout", String(options.timeoutSeconds), "--parallelism", String(options.parallelism), "--output", options.output.rawValue]
        let result = Output(clusterPlanSHA256: digest, projectUUID: plan.projectUUID, operationUUID: plan.operationUUID,
            stopOperationUUID: plan.stopOperationUUID, startOperationUUID: plan.startOperationUUID, phase: phase, retryArguments: retry)
        let output = if options.output == .json {
            String(decoding: try ControlPlaneCanonicalJSON.encode(result), as: UTF8.self) + "\n"
        } else {
            "Cluster Restart \(digest) \(phase)\n"
        }
        return CLIRunResult(standardOutput: output, exitCode: (options.dryRun || phase == "completed" ? CLIExitCode.success : .partialFailure).rawValue)
    }
}
