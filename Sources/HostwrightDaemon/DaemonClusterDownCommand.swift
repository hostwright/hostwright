import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightControlPlane
import HostwrightCore
import HostwrightManifest
import HostwrightReconciler
import HostwrightState
import Synchronization

final class DaemonClusterDownCommand: Sendable {
    private struct Approval: Sendable {
        let previous: ClusterInitialUpJournal.Entry
        let operation: UUID
        let options: ClusterInitialUpJournal.Options
        let assignments: [UUID: ClusterAssignmentBinding]
        let leaves: [UUID: String]
        let controlIntent: OperationGroupRecord?
        let publishedAt: Date
        let operatorGeneration: Int?
    }

    private struct Output: Encodable {
        struct Node: Encodable {
            let nodeUUID: UUID
            let outcome: ClusterInitialUpJournal.Outcome
        }
        let clusterPlanSHA256: String
        let operationUUID: UUID
        let projectUUID: UUID
        let nodes: [Node]
        let retryArguments: [String]
    }

    private struct Preview: Encodable {
        let clusterPlanSHA256: String
        let operationUUID: UUID
        let placement: ClusterPlacementMap
        let nodePlans: [ClusterNodePlanReference]
    }

    private let store: SQLiteStateStore
    private let dispatch: DaemonClusterWorkerLifecycleDispatch
    private let journal: ClusterInitialUpJournal
    private let authorization: DaemonClusterInitialUpAuthorization?
    private let controlEnvironment: (@Sendable (String) -> CLIEnvironment)?
    private let approvals = Mutex<[String: Approval]>([:])

    init(store: SQLiteStateStore, dispatch: DaemonClusterWorkerLifecycleDispatch, authorization: DaemonClusterInitialUpAuthorization?,
         controlEnvironment: (@Sendable (String) -> CLIEnvironment)? = nil) {
        self.store = store
        self.dispatch = dispatch
        journal = ClusterInitialUpJournal(store: store)
        self.authorization = authorization
        self.controlEnvironment = controlEnvironment
    }

    func run(_ options: LifecycleCLIOptions, text: String, subject: String, caller: ClusterLifecycleCaller?) async throws -> CLIRunResult {
        guard options.command == .down || options.command == .stop, options.cluster, options.serviceNames.isEmpty, options.stateDatabasePath == nil, options.runtimeProvider == .automatic,
              options.workloadProfileID == nil, options.workloadProfileSHA256 == nil,
              options.dryRun == (options.confirmationPlanSHA256 == nil), (1...300).contains(options.timeoutSeconds),
              (1...32).contains(options.parallelism), let authority = try dispatch.repository.controlAuthority() else {
            throw HostwrightDiagnostic(code: .daemonInvalid, message: "Cluster teardown requires a complete manifest and initialized control membership.")
        }
        let manifest = try ManifestValidator.validated(text)
        guard let name = manifest.project,
              let project = UUID(uuidString: HostwrightResourceUUID.legacy(kind: "project", identifier: "project-\(name)")),
              let previous = try journal.teardownBase(project: project, authority: authority),
              previous.outcomes.values.allSatisfy({ $0.status == .executed }),
              try ManifestCanonicalEncoder.encode(manifest) == previous.inputs.canonicalManifest else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        guard try !journal.hasUnfinishedDrain(project: project) else {
            throw HostwrightDiagnostic(code: .daemonConflict, message: "A confirmed drain is in progress for this project.")
        }
        let placements = try JSONDecoder().decode(ClusterPlacementMap.self, from: Data(previous.inputs.canonicalPlacementMapJSON.utf8))
        let graph = try ClusterReplicaActionGraph(manifest: manifest, placements: placements, controlNodeUUID: authority.controlNodeUUID)
        let schedule = try graph.downReplicaSchedule()
        let kind: ClusterInitialUpJournal.TeardownKind = options.command == .stop ? .stop : .down
        let stopFence: DaemonClusterInitialUpAuthorization.OperatorFence?
        if kind == .stop {
            guard let authorization else { throw ClusterAssignmentStateError.invalidAuthority }
            stopFence = try authorization.stopFence(options, project: project, caller: caller)
            guard stopFence?.subject == subject else { throw ClusterAssignmentStateError.invalidAuthority }
            try stopFence?.validate()
        } else {
            stopFence = nil
        }
        guard try !journal.hasActiveRestart(project: project, authority: authority) else { throw ClusterAssignmentStateError.conflictingReplay }
        guard try journal.loadTeardown(following: previous, schedule: schedule, authority: authority,
                                       kind: kind == .stop ? .down : .stop) == nil else {
            throw HostwrightDiagnostic(code: .daemonConflict, message: "A different cluster teardown owns these assignments.")
        }
        if previous.assignments[authority.controlNodeUUID] != nil {
            guard controlEnvironment != nil, previous.options.controlManifestPath != nil,
                  try daemonClusterControlManifestMatches(previous.options.controlManifestPath, options: options, caller: caller) else {
                throw ClusterAssignmentStateError.staleAssignment
            }
        }
        let requested = ClusterInitialUpJournal.Options(authority: authority, subject: subject,
            timeoutSeconds: options.timeoutSeconds, parallelism: options.parallelism, controlManifestPath: previous.options.controlManifestPath)
        if let digest = options.confirmationPlanSHA256 {
            let grant = try kind == .down ? authorization?.capture(caller, subject: subject, project: project, digest: digest,
                                                   timeoutSeconds: options.timeoutSeconds, parallelism: options.parallelism, command: .down) : nil
            let generation = stopFence?.generation ?? grant?.identityGeneration
            let requireAuthorization: @Sendable () throws -> Void = {
                try Task.checkCancellation()
                try stopFence?.validate()
                if let grant {
                    try self.authorization?.requireTeardown(grant, subject: subject, project: project, digest: digest,
                                                        timeoutSeconds: options.timeoutSeconds, parallelism: options.parallelism, command: .down)
                }
            }
            return try await StateUpgradeService(store: store).withSerializedLifecycleMutation {
                try requireAuthorization()
                guard try !self.journal.hasActiveRestart(project: project, authority: authority) else {
                    throw ClusterAssignmentStateError.conflictingReplay
                }
                let active: ClusterInitialUpJournal.Teardown
                if let saved = try self.journal.loadTeardown(following: previous, schedule: schedule, authority: authority, kind: kind) {
                    active = saved
                } else {
                    guard let approved = self.approvals.withLock({ $0[digest] }), approved.options == requested,
                          approved.previous == previous, approved.operatorGeneration == stopFence?.generation, Date().timeIntervalSince(approved.publishedAt) < 600 else {
                        throw ClusterPlanCommitmentError.confirmationMismatch
                    }
                    try self.requireNoPendingRun(project)
                    active = try self.journal.beginTeardown(operation: approved.operation, previous: previous, planSHA256: digest,
                        options: requested, assignments: approved.assignments, leaves: approved.leaves, schedule: schedule, authority: authority,
                        operatorGeneration: generation, controlIntent: approved.controlIntent, kind: kind)
                    _ = self.approvals.withLock { $0.removeValue(forKey: digest) }
                }
                guard active.entry.options == requested, active.entry.planSHA256 == digest,
                      active.operatorGeneration == stopFence?.generation else {
                    throw ClusterPlanCommitmentError.confirmationMismatch
                }
                let final = try await self.resume(active, previous: previous, graph: graph, schedule: schedule,
                    authority: authority, operatorGeneration: generation, requireAuthorization: requireAuthorization)
                return try self.render(final.entry, options: options)
            }
        }
        if let active = try journal.loadTeardown(following: previous, schedule: schedule, authority: authority, kind: kind) {
            guard active.entry.options == requested, active.operatorGeneration == stopFence?.generation else {
                throw ClusterPlanCommitmentError.confirmationMismatch
            }
            return try render(active.entry, options: options)
        }
        try requireNoPendingRun(project)
        return try await preview(previous: previous, graph: graph, placements: placements, schedule: schedule, authority: authority,
                                 requested: requested, options: options, stopFence: stopFence)
    }

    private func requireNoPendingRun(_ project: UUID) throws {
        guard try !ClusterControlRunJournal(store: store).hasPendingRun(project: project) else {
            throw HostwrightDiagnostic(code: .daemonConflict, message: "A confirmed Run still holds this project. Resume it with its original confirmation before teardown.")
        }
    }

    private func preview(
        previous: ClusterInitialUpJournal.Entry, graph: ClusterReplicaActionGraph, placements: ClusterPlacementMap, schedule: ClusterDownReplicaSchedule,
        authority: ClusterWorkerRemovalAuthority, requested: ClusterInitialUpJournal.Options, options: LifecycleCLIOptions,
        stopFence: DaemonClusterInitialUpAuthorization.OperatorFence?
    ) async throws -> CLIRunResult {
        let (approval, commitment) = try await prepare(previous: previous, graph: graph, schedule: schedule, authority: authority,
            requested: requested, command: options.command, operatorGeneration: stopFence?.generation, authorize: { try stopFence?.validate() })
        let digest = commitment.clusterPlanSHA256
        let now = Date()
        approvals.withLock { active in
            active = active.filter { now.timeIntervalSince($0.value.publishedAt) < 600 }
            if active.count < 64 { active[digest] = approval }
        }
        guard approvals.withLock({ $0[digest] != nil }) else { throw ClusterAssignmentStateError.conflictingReplay }
        if options.output == .json {
            let preview = Preview(clusterPlanSHA256: digest, operationUUID: approval.operation, placement: placements, nodePlans: commitment.nodePlans)
            return CLIRunResult(standardOutput: String(decoding: try ControlPlaneCanonicalJSON.encode(preview), as: UTF8.self) + "\n")
        }
        return CLIRunResult(standardOutput: renderText(digest: digest, nodes: [], options: options))
    }

    func prepareRestart(
        previous: ClusterInitialUpJournal.Entry, graph: ClusterReplicaActionGraph, schedule: ClusterDownReplicaSchedule,
        authority: ClusterWorkerRemovalAuthority, requested: ClusterInitialUpJournal.Options, generation: Int,
        authorize: @escaping @Sendable () throws -> Void
    ) async throws -> (ClusterInitialUpJournal.RestartPlan, OperationGroupRecord?) {
        guard try journal.loadTeardown(following: previous, schedule: schedule, authority: authority, kind: .stop) == nil,
              try journal.loadTeardown(following: previous, schedule: schedule, authority: authority, kind: .down) == nil else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        let (approval, commitment) = try await prepare(previous: previous, graph: graph, schedule: schedule, authority: authority,
            requested: requested, command: .stop, operatorGeneration: generation, authorize: authorize)
        let stopDigest = commitment.clusterPlanSHA256
        let restart = try deterministicUUID(kind: "cluster-restart-operation", identifier: "\(approval.operation):\(stopDigest)")
        let start = try deterministicUUID(kind: "cluster-restart-start", identifier: restart.uuidString.lowercased())
        let nodes = approval.assignments.map { node, binding in
            ClusterInitialUpJournal.RetainedStartPlan.Node(nodeUUID: node, binding: binding, serverSHA256: approval.leaves[node])
        }
        return (ClusterInitialUpJournal.RestartPlan(projectUUID: previous.projectUUID, operationUUID: restart,
            previousOperationUUID: previous.operationUUID, previousPlanSHA256: previous.planSHA256,
            stopOperationUUID: approval.operation, stopPlanSHA256: stopDigest, startOperationUUID: start,
            scheduleSHA256: try schedule.sha256(), options: requested, operatorGeneration: generation, stoppedNodes: nodes), approval.controlIntent)
    }

    func resumeRestartStop(
        _ plan: ClusterInitialUpJournal.RestartPlan, graph: ClusterReplicaActionGraph, schedule: ClusterDownReplicaSchedule,
        authority: ClusterWorkerRemovalAuthority, authorize: @escaping @Sendable () throws -> Void
    ) async throws -> ClusterInitialUpJournal.Teardown {
        guard let stop = try journal.loadTeardown(project: plan.projectUUID, schedule: schedule, authority: authority, kind: .stop),
              stop.entry.operationUUID == plan.stopOperationUUID, stop.entry.planSHA256 == plan.stopPlanSHA256 else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        if stop.nextWave == schedule.waves.count { return stop }
        guard let previous = try journal.teardownBase(project: plan.projectUUID, authority: authority),
              previous.operationUUID == plan.previousOperationUUID, previous.planSHA256 == plan.previousPlanSHA256 else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        return try await resume(stop, previous: previous, graph: graph, schedule: schedule, authority: authority,
                                operatorGeneration: plan.operatorGeneration, restart: plan, requireAuthorization: authorize)
    }

    private func prepare(
        previous: ClusterInitialUpJournal.Entry, graph: ClusterReplicaActionGraph, schedule: ClusterDownReplicaSchedule,
        authority: ClusterWorkerRemovalAuthority, requested: ClusterInitialUpJournal.Options, command: LifecycleCommandKind,
        operatorGeneration: Int?, authorize: @escaping @Sendable () throws -> Void
    ) async throws -> (Approval, ClusterPlanCommitment) {
        let scheduleSHA256 = try schedule.sha256()
        let verb = command.rawValue
        let identity = try String(decoding: ControlPlaneCanonicalJSON.encode(requested), as: UTF8.self)
        let operation = try deterministicUUID(kind: "cluster-\(verb)-operation",
            identifier: "\(previous.operationUUID):\(scheduleSHA256):\(identity)" + (operatorGeneration.map { ":\($0)" } ?? ""))
        let offers = try previous.assignments.mapValues { binding in
            guard binding.generation < Int64.max else { throw ClusterAssignmentStateError.invalidBinding }
            let scope = "\(operation):\(binding.assignmentUUID)"
            return try ClusterAssignmentOffer(assignmentUUID: deterministicUUID(kind: "cluster-\(verb)-assignment", identifier: scope),
                projectUUID: binding.projectUUID, generation: binding.generation + 1,
                fencingToken: deterministicUUID(kind: "cluster-\(verb)-fence", identifier: scope), inputs: previous.inputs)
        }
        let generations = offers.mapValues(\.generation)
        var assignments: [UUID: ClusterAssignmentBinding] = [:]
        var leaves: [UUID: String] = [:]
        var controlIntent: OperationGroupRecord?
        for (node, offer) in offers.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            try authorize()
            guard let prior = previous.assignments[node] else { throw ClusterAssignmentStateError.invalidBinding }
            if node == authority.controlNodeUUID {
                guard let controlEnvironment else { throw ClusterAssignmentStateError.invalidAuthority }
                let local = ClusterWorkerLifecyclePlanning(environment: controlEnvironment(requested.subject))
                let plan = try local.previewControlDown(options: controlOptions(requested, command: command), offer: offer, operationUUID: operation,
                    assignmentGenerations: generations, predecessor: prior, previousOperation: previous.operationUUID,
                    scheduleSHA256: scheduleSHA256, authority: authority)
                assignments[node] = try offer.confirmed(nodePlanSHA256: plan.planSHA256)
                controlIntent = try LifecycleSagaExecutor.acceptedWorkerIntent(plan)
                continue
            }
            let link = try dispatch.currentLink(node: node, authority: authority)
            let request = try ClusterWorkerPlanSliceRequest(targetNodeUUID: node, operationUUID: operation, offer: offer, command: command == .stop ? .stop : .down,
                timeoutSeconds: requested.timeoutSeconds, parallelism: requested.parallelism, assignmentGenerations: generations,
                down: .init(predecessor: prior, previousOperationUUID: previous.operationUUID, scheduleSHA256: scheduleSHA256))
            let hash: String
            do {
                hash = try await dispatch.planRemoteSlice(request, on: link, authority: authority, subject: requested.subject, timeout: .seconds(10),
                    authorize: authorize)
            } catch let refusal as ClusterWorkerPlanRefusal {
                guard try dispatch.currentLink(node: node, authority: authority).id == link.id else {
                    throw ClusterAssignmentStateError.invalidAuthority
                }
                try store.events.recordClusterPlanningRefusal(operation: operation, worker: node, reason: refusal.reason)
                throw refusal
            }
            guard try dispatch.currentLink(node: node, authority: authority).id == link.id else { throw ClusterAssignmentStateError.invalidAuthority }
            assignments[node] = try offer.confirmed(nodePlanSHA256: hash)
            leaves[node] = link.session.worker.certificateSHA256
        }
        try authorize()
        let references = try assignments.map { node, binding in
            try ClusterNodePlanReference(nodeUUID: node, assignmentGeneration: binding.generation, nodePlanSHA256: binding.nodePlanSHA256)
        }
        let commitment = try ClusterPlanCommitment(nodePlans: references,
            crossNodeDependencyEdges: Array(graph.dependencies.filter { $0.dependent.nodeUUID != $0.prerequisite.nodeUUID }))
        let approval = Approval(previous: previous, operation: operation, options: requested, assignments: assignments,
                                leaves: leaves, controlIntent: controlIntent, publishedAt: Date(), operatorGeneration: operatorGeneration)
        return (approval, commitment)
    }

    private func resume(
        _ active: ClusterInitialUpJournal.Teardown, previous: ClusterInitialUpJournal.Entry, graph: ClusterReplicaActionGraph,
        schedule: ClusterDownReplicaSchedule, authority: ClusterWorkerRemovalAuthority, operatorGeneration: Int?,
        restart: ClusterInitialUpJournal.RestartPlan? = nil,
        requireAuthorization: @escaping @Sendable () throws -> Void
    ) async throws -> ClusterInitialUpJournal.Teardown {
        var progress = active
        let entry = active.entry
        let kind = active.kind
        let scheduleSHA256 = try schedule.sha256()
        let generations = entry.assignments.mapValues(\.generation)
        while schedule.waves.indices.contains(progress.nextWave) {
            let wave = progress.nextWave
            let placements = Dictionary(grouping: schedule.waves[wave], by: \.nodeUUID)
            let pending = Set(placements.keys).subtracting(progress.verifiedNodesInWave).sorted { $0.uuidString < $1.uuidString }
            for node in pending {
                try requireAuthorization()
                guard let binding = entry.assignments[node], let prior = previous.assignments[node], let targets = placements[node] else {
                    throw ClusterAssignmentStateError.invalidBinding
                }
                let targetsByID = Set(targets.map(\.placementID))
                let gates = try graph.lifecycleGates(for: node, projectUUID: entry.projectUUID, generations: generations, direction: .teardown)
                    .filter { targetsByID.contains($0.waitingPlacementID) }
                if node == authority.controlNodeUUID {
                    let startedAt = ContinuousClock.now
                    guard let controlEnvironment, let manifestPath = entry.options.controlManifestPath else {
                        throw ClusterAssignmentStateError.invalidAuthority
                    }
                    let environment = controlEnvironment(entry.options.subject)
                    let local = ClusterWorkerLifecyclePlanning(environment: environment)
                    let down = ClusterControlDownWave(wave: .init(predecessor: prior, index: wave), schedule: schedule,
                        previousOperation: previous.operationUUID, manifestPath: manifestPath, operatorGeneration: operatorGeneration, kind: kind)
                    do {
                        guard let dependencies = try await dependencyEvidence(gates, entry: entry, previous: previous, schedule: schedule,
                            authority: authority, kind: kind, restart: restart, requireAuthorization: requireAuthorization) else { continue }
                        let evidence = try dependencies.controlEvidence(dispatch: dispatch, authority: authority, authorize: requireAuthorization)
                        let result = try await local.executeControlDown(options: controlOptions(entry.options, command: kind == .stop ? .stop : .down, digest: binding.nodePlanSHA256),
                            binding: binding, operationUUID: entry.operationUUID, assignmentGenerations: generations, down: down,
                            authority: authority, controlEvidence: evidence, authorize: requireAuthorization)
                        guard result.status == .succeeded || result.status == .alreadySucceeded || result.status == .interrupted else { continue }
                        progress = try await ClusterAssignedReadinessCollection(store: store, runtime: environment.runtimeAdapterForProvider,
                            allowRecordingInventory: environment.clusterWorkerResetRuntimeMode.allowsRecordingInventory)
                            .recordControlTeardownWave(binding: binding, operation: entry.operationUUID, down: down, authority: authority,
                                latencyMilliseconds: DaemonClusterWorkerLifecycleDispatch.assignmentLatency(since: startedAt), authorize: requireAuthorization)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        try requireAuthorization()
                        guard try dispatch.repository.controlAuthority() == authority else { throw ClusterAssignmentStateError.invalidAuthority }
                    }
                    continue
                }
                let offer = try ClusterAssignmentOffer(assignmentUUID: binding.assignmentUUID, projectUUID: binding.projectUUID,
                                                       generation: binding.generation, fencingToken: binding.fencingToken, inputs: entry.inputs)
                let request = try ClusterWorkerPlanSliceRequest(targetNodeUUID: node, operationUUID: entry.operationUUID, offer: offer, command: kind == .stop ? .stop : .down,
                    timeoutSeconds: entry.options.timeoutSeconds, parallelism: entry.options.parallelism, assignmentGenerations: generations,
                    down: .init(predecessor: prior, previousOperationUUID: previous.operationUUID, scheduleSHA256: scheduleSHA256, wave: wave))
                let link: DaemonClusterControlLinks.Link
                let participants: [DaemonClusterControlLinks.Link]
                let observations: [ClusterDependencyFact]
                let startedAt = ContinuousClock.now
                do {
                    link = try dispatch.currentLink(node: node, authority: authority)
                    if let restart,
                       restart.stoppedNodes.first(where: { $0.nodeUUID == node })?.serverSHA256 != link.session.worker.certificateSHA256 { continue }
                    guard let dependencies = try await dependencyEvidence(gates, entry: entry, previous: previous, schedule: schedule,
                        authority: authority, kind: kind, restart: restart, requireAuthorization: requireAuthorization) else { continue }
                    participants = dependencies.sources + [link]
                    let requireParticipants: @Sendable () throws -> Void = { [dispatch] in
                        try requireAuthorization()
                        guard dispatch.links.areCurrent(participants), try Self.areFresh(dependencies.facts) else {
                            throw ClusterDependencyFactError.unauthorizedSource
                        }
                        try dispatch.requireEnrolledWorkers(participants, authority: authority)
                    }
                    try requireParticipants()
                    let timeout = Duration.seconds(entry.options.timeoutSeconds)
                    var result = try await dispatch.executeRemoteSlice(request, on: link, confirmation: binding.nodePlanSHA256,
                        timeout: timeout, subject: entry.options.subject, authorize: requireParticipants)
                    try requireAuthorization()
                    if let wait = result.waitingPlacementID, targetsByID.contains(wait) {
                        guard !dependencies.facts.isEmpty else { continue }
                        try await deliver(dependencies.facts, to: link, binding: binding,
                            operation: entry.operationUUID, requireAuthorization: requireParticipants)
                        try requireParticipants()
                        result = try await dispatch.executeRemoteSlice(request, on: link, confirmation: binding.nodePlanSHA256,
                            timeout: timeout, subject: entry.options.subject, authorize: requireParticipants)
                    }
                    guard result.status == .succeeded || result.status == .alreadySucceeded ||
                            (result.status == .interrupted && result.waitingPlacementID == nil) else { continue }
                    let evidence = try targets.map { placement in
                        try ClusterDependencyTarget(projectUUID: entry.projectUUID, nodeUUID: node, placementID: placement.placementID,
                                                    placementEpoch: placement.epoch, assignmentGeneration: binding.generation)
                    }
                    observations = try await collect(evidence, from: link, binding: binding, operation: entry.operationUUID,
                                                     requireAuthorization: requireAuthorization)
                    guard observations.count == evidence.count, observations.allSatisfy({ $0.state == .stopped && $0.resourceUUID != nil }) else { continue }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    try requireAuthorization()
                    guard try dispatch.repository.controlAuthority() == authority else { throw ClusterAssignmentStateError.invalidAuthority }
                    continue
                }
                _ = try dispatch.links.recordIfCurrent(link, requiring: participants) {
                    do { try link.session.requireUnfenced() }
                    catch ClusterEnrolledLinkError.unauthorizedPeer { return }
                    try requireAuthorization()
                    try dispatch.requireEnrolledWorkers(participants, authority: authority)
                    guard try Self.areFresh(observations) else { return }
                    progress = try journal.recordTeardownReceipt(operation: entry.operationUUID, wave: wave, node: node, binding: binding,
                        placements: targetsByID, leaf: link.session.worker.certificateSHA256, schedule: schedule, authority: authority,
                        operatorGeneration: operatorGeneration,
                        latencyMilliseconds: DaemonClusterWorkerLifecycleDispatch.assignmentLatency(since: startedAt), kind: kind)
                }
            }
            guard progress.nextWave > wave else { return progress }
        }
        return progress
    }

    private func controlOptions(_ options: ClusterInitialUpJournal.Options, command: LifecycleCommandKind, digest: String? = nil) throws -> LifecycleCLIOptions {
        guard let path = options.controlManifestPath else { throw ClusterAssignmentStateError.invalidBinding }
        return LifecycleCLIOptions(command: command, manifestPath: path, confirmationPlanSHA256: digest, dryRun: digest == nil,
                                   timeoutSeconds: options.timeoutSeconds, parallelism: options.parallelism)
    }

    private func dependencyEvidence(
        _ gates: [ClusterLifecycleDependencyGate], entry: ClusterInitialUpJournal.Entry, previous: ClusterInitialUpJournal.Entry,
        schedule: ClusterDownReplicaSchedule, authority: ClusterWorkerRemovalAuthority, kind: ClusterInitialUpJournal.TeardownKind,
        restart: ClusterInitialUpJournal.RestartPlan?,
        requireAuthorization: @Sendable () throws -> Void
    ) async throws -> DaemonClusterWorkerLifecycleDispatch.DependencyEvidence? {
        let targets = Dictionary(grouping: Set(gates.map(\.required)), by: \.nodeUUID)
        var facts: [ClusterDependencyFact] = []
        var sources: [DaemonClusterControlLinks.Link] = []
        for (source, requested) in targets.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            guard let sourceBinding = entry.assignments[source] else { throw ClusterAssignmentStateError.invalidBinding }
            if source == authority.controlNodeUUID {
                guard let controlEnvironment, let predecessor = previous.assignments[source] else {
                    throw ClusterAssignmentStateError.invalidAuthority
                }
                let environment = controlEnvironment(entry.options.subject)
                let collector = ClusterAssignedReadinessCollection(store: store, runtime: environment.runtimeAdapterForProvider,
                    allowRecordingInventory: environment.clusterWorkerResetRuntimeMode.allowsRecordingInventory)
                for offset in stride(from: 0, to: requested.count, by: 256) {
                    let page = Array(requested[offset..<min(offset + 256, requested.count)])
                    facts += try await collector.collectControlDown(page, binding: sourceBinding, operation: entry.operationUUID,
                        predecessor: predecessor, previousOperation: previous.operationUUID, schedule: schedule, authority: authority, kind: kind,
                        authorize: requireAuthorization)
                }
                continue
            }
            let sourceLink = try dispatch.currentLink(node: source, authority: authority)
            if let restart,
               restart.stoppedNodes.first(where: { $0.nodeUUID == source })?.serverSHA256 != sourceLink.session.worker.certificateSHA256 { return nil }
            let observed = try await collect(requested, from: sourceLink, binding: sourceBinding, operation: entry.operationUUID,
                                             requireAuthorization: requireAuthorization)
            guard try dispatch.currentLink(node: source, authority: authority).id == sourceLink.id else { return nil }
            sources.append(sourceLink)
            facts.append(contentsOf: observed)
        }
        let evidence = DaemonClusterWorkerLifecycleDispatch.DependencyEvidence(facts: facts, sources: sources)
        return try evidence.satisfies(gates, operation: entry.operationUUID) ? evidence : nil
    }

    private func deliver(
        _ facts: [ClusterDependencyFact], to link: DaemonClusterControlLinks.Link, binding: ClusterAssignmentBinding,
        operation: UUID, requireAuthorization: @escaping @Sendable () throws -> Void
    ) async throws {
        for offset in stride(from: 0, to: facts.count, by: 256) {
            try requireAuthorization()
            try await dispatch.deliverReadiness(.init(targetNodeUUID: link.target.nodeUUID, operationUUID: operation,
                binding: binding, facts: Array(facts[offset..<min(offset + 256, facts.count)])), on: link, timeout: .seconds(5),
                authorize: requireAuthorization)
        }
    }

    private static func areFresh(_ observations: [ClusterDependencyFact]) throws -> Bool {
        guard let now = try Int64(exactly: ClusterEnrolledLinkHandshake.milliseconds()) else { return false }
        let earliest = now - ClusterDependencyFactRepository.maximumReadyAgeMilliseconds
        let latest = now + ClusterDependencyFactRepository.maximumClockLeadMilliseconds
        return observations.allSatisfy { (earliest...latest).contains($0.observedAtMilliseconds) }
    }

    private func collect(
        _ targets: [ClusterDependencyTarget], from link: DaemonClusterControlLinks.Link, binding: ClusterAssignmentBinding,
        operation: UUID, requireAuthorization: @Sendable () throws -> Void
    ) async throws -> [ClusterDependencyFact] {
        var facts: [ClusterDependencyFact] = []
        let sorted = targets.sorted { $0.placementID.uuidString < $1.placementID.uuidString }
        for offset in stride(from: 0, to: sorted.count, by: 256) {
            try requireAuthorization()
            facts += try await dispatch.collectReadiness(.init(targetNodeUUID: link.target.nodeUUID, operationUUID: operation,
                binding: binding, targets: Array(sorted[offset..<min(offset + 256, sorted.count)])), on: link, timeout: .seconds(40))
        }
        return facts
    }

    private func render(_ entry: ClusterInitialUpJournal.Entry, options: LifecycleCLIOptions) throws -> CLIRunResult {
        let nodes = entry.outcomes.sorted { $0.key.uuidString < $1.key.uuidString }.map {
            Output.Node(nodeUUID: $0.key, outcome: $0.value)
        }
        let complete = entry.outcomes.values.allSatisfy { $0.status == .executed }
        let text = if options.output == .json {
            try String(decoding: ControlPlaneCanonicalJSON.encode(Output(clusterPlanSHA256: entry.planSHA256, operationUUID: entry.operationUUID,
                projectUUID: entry.projectUUID, nodes: nodes,
                retryArguments: retryArguments(digest: entry.planSHA256, options: options) + ["--output", "json"])), as: UTF8.self) + "\n"
        } else {
            renderText(digest: entry.planSHA256, nodes: nodes, options: options)
        }
        return CLIRunResult(standardOutput: text, exitCode: complete ? 0 : CLIExitCode.partialFailure.rawValue)
    }

    private func retryArguments(digest: String, options: LifecycleCLIOptions) -> [String] {
        [options.command.rawValue, options.manifestPath, "--cluster", "--confirm-plan", digest, "--timeout", String(options.timeoutSeconds),
         "--parallelism", String(options.parallelism)] + options.manifestPinArguments
    }

    private func renderText(digest: String, nodes: [Output.Node], options: LifecycleCLIOptions) -> String {
        let path = "'" + options.manifestPath.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let retry = "hostwright \(options.command.rawValue) \(path) " + retryArguments(digest: digest, options: options).dropFirst(2).joined(separator: " ")
        let lines = ["Cluster plan \(digest)"] + nodes.map { "Worker \($0.nodeUUID.uuidString.lowercased()) \($0.outcome.status.rawValue)" }
        return (lines + [retry]).joined(separator: "\n") + "\n"
    }

    private func deterministicUUID(kind: String, identifier: String) throws -> UUID {
        guard let value = UUID(uuidString: HostwrightResourceUUID.legacy(kind: kind, identifier: identifier)) else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        return value
    }
}
