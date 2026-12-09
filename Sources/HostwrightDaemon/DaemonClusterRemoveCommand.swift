import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightControlPlane
import HostwrightCore
import HostwrightManifest
import HostwrightReconciler
import HostwrightState
import Synchronization

final class DaemonClusterRemoveCommand: Sendable {
    private struct Approval: Sendable {
        let plan: ClusterInitialUpJournal.RemovalPlan
        let controlIntent: OperationGroupRecord?
        let publishedAt: Date
    }

    private struct Output: Encodable {
        let clusterPlanSHA256: String
        let operationUUID: UUID
        let projectUUID: UUID
        let downOperationUUID: UUID
        let downPlanSHA256: String
        let nodePlans: [ClusterNodePlanReference]
        let completedNodes: [UUID]
        let retryArguments: [String]
    }

    let store: SQLiteStateStore
    let dispatch: DaemonClusterWorkerLifecycleDispatch
    let journal: ClusterInitialUpJournal
    private let authorization: DaemonClusterInitialUpAuthorization?
    let controlEnvironment: (@Sendable (String) -> CLIEnvironment)?
    private let approvals = Mutex<[String: Approval]>([:])

    init(store: SQLiteStateStore, dispatch: DaemonClusterWorkerLifecycleDispatch,
         authorization: DaemonClusterInitialUpAuthorization?, controlEnvironment: (@Sendable (String) -> CLIEnvironment)?) {
        self.store = store
        self.dispatch = dispatch
        self.authorization = authorization
        self.controlEnvironment = controlEnvironment
        journal = ClusterInitialUpJournal(store: store)
    }

    func run(_ options: LifecycleCLIOptions, text: String, subject: String, caller: ClusterLifecycleCaller?) async throws -> CLIRunResult {
        let manifest = try ManifestValidator.validated(text)
        return try await run(options, manifest: manifest, subject: subject, caller: caller, purpose: nil) { authorization, project in
            try authorization.removalFence(options, project: project, caller: caller)
        }
    }

    func runCleanup(_ request: ClusterCleanupRequest, caller: ClusterLifecycleCaller) async throws -> CLIRunResult? {
        guard let name = request.manifest.project,
              let project = UUID(uuidString: HostwrightResourceUUID.legacy(kind: "project", identifier: "project-\(name)")),
              try journal.load(project: project) != nil else { return nil }
        guard request.stateDatabasePath == store.path, !request.hasProfile else {
            throw HostwrightDiagnostic(code: .commandUsage, message: "Cluster cleanup requires managed daemon state and a plain manifest.")
        }
        let digest: String?
        switch request.confirmation {
        case .dryRun:
            digest = nil
        case .confirmed(let token):
            guard token.wholeMatch(of: /cleanup-cluster-[0-9a-f]{64}/) != nil else {
                throw HostwrightDiagnostic(code: .confirmationMismatch, message: "Run cluster cleanup dry-run to get its current confirmation token.")
            }
            digest = String(token.dropFirst(ClusterCleanupRequest.confirmationPrefix.count))
        }
        let options = LifecycleCLIOptions(command: .rm, manifestPath: request.manifestPath, confirmationPlanSHA256: digest,
            dryRun: digest == nil, cluster: true, timeoutSeconds: 30, parallelism: 1)
        do {
            return try await run(options, manifest: request.manifest, subject: caller.actor.identifier, caller: caller, purpose: .cleanup) {
                try $0.cleanupFence(request, project: $1, caller: caller)
            }
        } catch ClusterPlanCommitmentError.confirmationMismatch, ClusterAssignmentStateError.staleAssignment {
            throw HostwrightDiagnostic(code: .confirmationMismatch, message: "The cluster cleanup token or its assigned inventory changed.")
        }
    }

    private func run(
        _ options: LifecycleCLIOptions, manifest: HostwrightManifest, subject: String, caller: ClusterLifecycleCaller?,
        purpose: ClusterInitialUpJournal.RemovalPlan.Purpose?,
        operatorFence: (DaemonClusterInitialUpAuthorization, UUID) throws -> DaemonClusterInitialUpAuthorization.OperatorFence
    ) async throws -> CLIRunResult {
        guard options.command == .rm, options.cluster, options.serviceNames.isEmpty, options.stateDatabasePath == nil,
              options.runtimeProvider == .automatic, options.workloadProfileID == nil, options.workloadProfileSHA256 == nil,
              options.operationIdempotencyKeySHA256 == nil, options.dryRun == (options.confirmationPlanSHA256 == nil),
              (1...300).contains(options.timeoutSeconds), (1...32).contains(options.parallelism),
              let authority = try dispatch.repository.controlAuthority() else {
            throw HostwrightDiagnostic(code: .daemonInvalid, message: "Cluster rm requires a complete manifest and initialized control membership.")
        }
        guard let name = manifest.project,
              let project = UUID(uuidString: HostwrightResourceUUID.legacy(kind: "project", identifier: "project-\(name)")),
              let previous = try journal.load(project: project), previous.options.matches(authority),
              try ManifestCanonicalEncoder.encode(manifest) == previous.inputs.canonicalManifest else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        let placements = try JSONDecoder().decode(ClusterPlacementMap.self, from: Data(previous.inputs.canonicalPlacementMapJSON.utf8))
        let graph = try ClusterReplicaActionGraph(manifest: manifest, placements: placements, controlNodeUUID: authority.controlNodeUUID)
        let schedule = try graph.downReplicaSchedule()
        guard let down = try journal.loadTeardown(project: project, schedule: schedule, authority: authority),
              down.nextWave == schedule.waves.count,
              try daemonClusterControlManifestMatches(down.entry.options.controlManifestPath, options: options, caller: caller) else {
            throw HostwrightDiagnostic(code: .daemonConflict, message: "Complete the confirmed cluster Down before running cluster \(purpose?.rawValue ?? "rm").")
        }
        guard let authorization else { throw ClusterAssignmentStateError.invalidAuthority }
        let fence = try operatorFence(authorization, project)
        guard fence.subject == subject else { throw ClusterAssignmentStateError.invalidAuthority }
        let authorize: @Sendable () throws -> Void = {
            try Task.checkCancellation()
            try fence.validate()
        }
        try authorize()
        let requested = ClusterInitialUpJournal.Options(authority: authority, subject: subject, timeoutSeconds: options.timeoutSeconds,
            parallelism: options.parallelism, controlManifestPath: down.entry.options.controlManifestPath)
        if let digest = options.confirmationPlanSHA256 {
            return try await StateUpgradeService(store: store).withSerializedLifecycleMutation(lockWaitMilliseconds: 30_000) {
                try authorize()
                let saved: ClusterInitialUpJournal.Removal
                if let existing = try journal.loadRemoval(project: project, schedule: schedule, authority: authority) {
                    saved = existing
                } else {
                    guard let approved = approvals.withLock({ $0[digest] }), approved.plan.options == requested,
                          approved.plan.operatorGeneration == fence.generation, approved.plan.purpose == purpose, Date().timeIntervalSince(approved.publishedAt) < 600 else {
                        throw ClusterPlanCommitmentError.confirmationMismatch
                    }
                    for node in approved.plan.nodes where node.serverSHA256 != nil {
                        _ = try currentLink(node, authority: authority)
                    }
                    try authorize()
                    saved = try journal.beginRemoval(approved.plan, confirmation: digest, schedule: schedule, authority: authority,
                        controlIntent: approved.controlIntent)
                    _ = approvals.withLock { $0.removeValue(forKey: digest) }
                }
                guard saved.plan.options == requested, saved.plan.operatorGeneration == fence.generation,
                      saved.plan.purpose == purpose, try saved.plan.sha256() == digest else {
                    throw ClusterPlanCommitmentError.confirmationMismatch
                }
                let final = try await resume(saved, down: down, graph: graph, schedule: schedule, authority: authority, authorize: authorize)
                return try render(final.plan, completed: final.completedNodes, options: options)
            }
        }
        if let saved = try journal.loadRemoval(project: project, schedule: schedule, authority: authority) {
            guard saved.plan.options == requested, saved.plan.operatorGeneration == fence.generation, saved.plan.purpose == purpose else {
                throw ClusterPlanCommitmentError.confirmationMismatch
            }
            return try render(saved.plan, completed: saved.completedNodes, options: options)
        }
        let plan = try await preview(down: down, schedule: schedule, authority: authority, options: requested,
            operatorGeneration: fence.generation, purpose: purpose, authorize: authorize)
        return try render(plan, completed: [], options: options)
    }

    private func preview(
        down: ClusterInitialUpJournal.Teardown, schedule: ClusterDownReplicaSchedule, authority: ClusterWorkerRemovalAuthority,
        options: ClusterInitialUpJournal.Options, operatorGeneration: Int,
        purpose: ClusterInitialUpJournal.RemovalPlan.Purpose?, authorize: @Sendable @escaping () throws -> Void
    ) async throws -> ClusterInitialUpJournal.RemovalPlan {
        let optionsDigest = Data(try ControlPlaneCanonicalJSON.encode(options)).base64EncodedString()
        let operation = try deterministicUUID(kind: purpose == .cleanup ? "cluster-cleanup-operation" : "cluster-removal-operation",
            seed: "\(down.entry.operationUUID):\(down.entry.planSHA256):\(operatorGeneration):\(optionsDigest)")
        let offers = try down.entry.assignments.mapValues { binding in
            guard binding.generation < Int64.max else { throw ClusterAssignmentStateError.invalidBinding }
            let seed = "\(operation):\(binding.assignmentUUID)"
            return try ClusterAssignmentOffer(assignmentUUID: deterministicUUID(kind: "cluster-removal-assignment", seed: seed),
                projectUUID: binding.projectUUID, generation: binding.generation + 1,
                fencingToken: deterministicUUID(kind: "cluster-removal-fence", seed: seed), inputs: down.entry.inputs)
        }
        let generations = offers.mapValues(\.generation)
        var nodes: [ClusterInitialUpJournal.RemovalPlan.Node] = []
        var controlIntent: OperationGroupRecord?
        for (node, offer) in offers.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            try authorize()
            if node == authority.controlNodeUUID {
                guard let controlEnvironment else { throw ClusterAssignmentStateError.invalidAuthority }
                let planner = ClusterWorkerLifecyclePlanning(environment: controlEnvironment(options.subject))
                let local = try planner.previewControlRemoval(options: controlOptions(options), offer: offer, operationUUID: operation,
                    assignmentGenerations: generations, down: down, schedule: schedule, authority: authority, cleanup: purpose == .cleanup)
                nodes.append(.init(nodeUUID: node, binding: try offer.confirmed(nodePlanSHA256: local.planSHA256), serverSHA256: nil))
                controlIntent = try LifecycleSagaExecutor.acceptedWorkerIntent(local)
                continue
            }
            let link = try dispatch.currentLink(node: node, authority: authority)
            let request = try workerRequest(node, offer: offer, operation: operation, options: options, generations: generations, down: down, cleanup: purpose == .cleanup)
            let hash = try await dispatch.planRemoteSlice(request, on: link, authority: authority, subject: options.subject,
                timeout: .seconds(options.timeoutSeconds), authorize: authorize)
            guard try dispatch.currentLink(node: node, authority: authority).id == link.id else {
                throw ClusterAssignmentStateError.invalidAuthority
            }
            nodes.append(.init(nodeUUID: node, binding: try offer.confirmed(nodePlanSHA256: hash),
                               serverSHA256: link.session.worker.certificateSHA256))
        }
        try authorize()
        guard try journal.loadTeardown(project: down.entry.projectUUID, schedule: schedule, authority: authority) == down else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        let plan = ClusterInitialUpJournal.RemovalPlan(projectUUID: down.entry.projectUUID, operationUUID: operation,
            downOperationUUID: down.entry.operationUUID, downPlanSHA256: down.entry.planSHA256,
            downScheduleSHA256: try schedule.sha256(), options: options, operatorGeneration: operatorGeneration, nodes: nodes, purpose: purpose)
        let digest = try plan.sha256()
        let now = Date()
        approvals.withLock { pending in
            pending = pending.filter { now.timeIntervalSince($0.value.publishedAt) < 600 }
            if pending.count < 64 || pending[digest] != nil {
                pending[digest] = Approval(plan: plan, controlIntent: controlIntent, publishedAt: now)
            }
        }
        guard approvals.withLock({ $0[digest] != nil }) else { throw ClusterAssignmentStateError.conflictingReplay }
        return plan
    }

    func currentLink(_ node: ClusterInitialUpJournal.RemovalPlan.Node, authority: ClusterWorkerRemovalAuthority) throws -> DaemonClusterControlLinks.Link {
        let link = try dispatch.currentLink(node: node.nodeUUID, authority: authority)
        guard link.session.worker.certificateSHA256 == node.serverSHA256 else { throw ClusterAssignmentStateError.invalidAuthority }
        try link.session.requireUnfenced()
        return link
    }

    func controlOptions(_ options: ClusterInitialUpJournal.Options, confirmation: String? = nil) throws -> LifecycleCLIOptions {
        guard let path = options.controlManifestPath else { throw ClusterAssignmentStateError.invalidBinding }
        return LifecycleCLIOptions(command: .rm, manifestPath: path, confirmationPlanSHA256: confirmation, dryRun: confirmation == nil,
                                   timeoutSeconds: options.timeoutSeconds, parallelism: options.parallelism)
    }

    func workerRequest(
        _ node: UUID, offer: ClusterAssignmentOffer, operation: UUID, options: ClusterInitialUpJournal.Options,
        generations: [UUID: Int64], down: ClusterInitialUpJournal.Teardown, cleanup: Bool
    ) throws -> ClusterWorkerPlanSliceRequest {
        guard let predecessor = down.entry.assignments[node] else { throw ClusterAssignmentStateError.staleAssignment }
        return try .init(targetNodeUUID: node, operationUUID: operation, offer: offer, command: .remove,
            timeoutSeconds: options.timeoutSeconds, parallelism: options.parallelism, assignmentGenerations: generations,
            removal: .init(predecessor: predecessor, previousOperationUUID: down.entry.operationUUID, cleanup: cleanup))
    }

    private func deterministicUUID(kind: String, seed: String) throws -> UUID {
        guard let result = UUID(uuidString: HostwrightResourceUUID.legacy(kind: kind, identifier: seed)) else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        return result
    }

    private func render(_ plan: ClusterInitialUpJournal.RemovalPlan, completed: Set<UUID>, options: LifecycleCLIOptions) throws -> CLIRunResult {
        let digest = try plan.sha256()
        let status: CLIExitCode = options.dryRun || completed.count == plan.nodes.count ? .success : .partialFailure
        if plan.purpose == .cleanup {
            let token = ClusterCleanupRequest.confirmationPrefix + digest
            let nodes = plan.nodes.map { node in
                let state = options.dryRun ? "planned" : completed.contains(node.nodeUUID) ? "verified" : "pending"
                return "\(node.nodeUUID.uuidString.lowercased()) \(state) cleanup-node-\(node.binding.nodePlanSHA256)"
            }
            let summary = ["Cluster cleanup confirmation token \(token)"] + nodes
            return CLIRunResult(standardOutput: summary.joined(separator: "\n") + "\n", exitCode: status.rawValue)
        }
        let references = try plan.nodes.map {
            try ClusterNodePlanReference(nodeUUID: $0.nodeUUID, assignmentGeneration: $0.binding.generation,
                                         nodePlanSHA256: $0.binding.nodePlanSHA256)
        }
        let retry = ["rm", options.manifestPath, "--cluster", "--confirm-plan", digest,
                     "--timeout", String(options.timeoutSeconds), "--parallelism", String(options.parallelism)] + options.manifestPinArguments
        let output = Output(clusterPlanSHA256: digest, operationUUID: plan.operationUUID, projectUUID: plan.projectUUID,
            downOperationUUID: plan.downOperationUUID, downPlanSHA256: plan.downPlanSHA256, nodePlans: references,
            completedNodes: plan.nodes.map(\.nodeUUID).filter { completed.contains($0) }, retryArguments: retry)
        let text = if options.output == .json {
            String(decoding: try ControlPlaneCanonicalJSON.encode(output), as: UTF8.self) + "\n"
        } else {
            "Cluster rm plan \(digest)\n\(completed.count)/\(plan.nodes.count) nodes verified\n"
        }
        return CLIRunResult(standardOutput: text, exitCode: status.rawValue)
    }
}
