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
        guard options.cluster, options.serviceNames.isEmpty, options.stateDatabasePath == nil, options.runtimeProvider == .automatic,
              options.workloadProfileID == nil, options.workloadProfileSHA256 == nil,
              options.dryRun == (options.confirmationPlanSHA256 == nil), (1...300).contains(options.timeoutSeconds),
              (1...32).contains(options.parallelism), let authority = try dispatch.repository.controlAuthority() else {
            throw HostwrightDiagnostic(code: .daemonInvalid, message: "Cluster down requires a complete manifest and initialized control membership.")
        }
        let manifest = try ManifestValidator.validated(text)
        guard let name = manifest.project,
              let project = UUID(uuidString: HostwrightResourceUUID.legacy(kind: "project", identifier: "project-\(name)")),
              let previous = try journal.load(project: project), previous.options.matches(authority),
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
        if previous.assignments[authority.controlNodeUUID] != nil {
            guard controlEnvironment != nil, let path = previous.options.controlManifestPath,
                  try HostwrightLocalPathResolver.normalizedAbsolutePath(options.manifestPath, role: "control manifest") == path else {
                throw ClusterAssignmentStateError.staleAssignment
            }
            guard !graph.dependencies.contains(where: { edge in
                edge.dependent.nodeUUID != edge.prerequisite.nodeUUID &&
                    (edge.dependent.nodeUUID == authority.controlNodeUUID || edge.prerequisite.nodeUUID == authority.controlNodeUUID)
            }) else {
                throw HostwrightDiagnostic(code: .daemonInvalid, message: "Control and worker replicas cannot share a cross-node teardown dependency yet.")
            }
        }
        let requested = ClusterInitialUpJournal.Options(authority: authority, subject: subject,
            timeoutSeconds: options.timeoutSeconds, parallelism: options.parallelism, controlManifestPath: previous.options.controlManifestPath)
        if let digest = options.confirmationPlanSHA256 {
            let grant = try authorization?.capture(caller, subject: subject, project: project, digest: digest,
                                                   timeoutSeconds: options.timeoutSeconds, parallelism: options.parallelism, command: .down)
            let requireAuthorization: @Sendable () throws -> Void = {
                try Task.checkCancellation()
                if let grant {
                    try self.authorization?.requireDown(grant, subject: subject, project: project, digest: digest,
                                                        timeoutSeconds: options.timeoutSeconds, parallelism: options.parallelism)
                }
            }
            return try await StateUpgradeService(store: store).withSerializedLifecycleMutation {
                try requireAuthorization()
                let active: ClusterInitialUpJournal.Teardown
                if let saved = try self.journal.loadTeardown(project: project, schedule: schedule, authority: authority) {
                    active = saved
                } else {
                    guard let approved = self.approvals.withLock({ $0[digest] }), approved.options == requested,
                          approved.previous == previous, Date().timeIntervalSince(approved.publishedAt) < 600 else {
                        throw ClusterPlanCommitmentError.confirmationMismatch
                    }
                    active = try self.journal.beginTeardown(operation: approved.operation, previous: previous, planSHA256: digest,
                        options: requested, assignments: approved.assignments, leaves: approved.leaves, schedule: schedule, authority: authority,
                        operatorGeneration: grant?.identityGeneration, controlIntent: approved.controlIntent)
                    _ = self.approvals.withLock { $0.removeValue(forKey: digest) }
                }
                guard active.entry.options == requested, active.entry.planSHA256 == digest else {
                    throw ClusterPlanCommitmentError.confirmationMismatch
                }
                let final = try await self.resume(active, previous: previous, graph: graph, schedule: schedule,
                    authority: authority, operatorGeneration: grant?.identityGeneration, requireAuthorization: requireAuthorization)
                return try self.render(final.entry, options: options)
            }
        }
        if let active = try journal.loadTeardown(project: project, schedule: schedule, authority: authority) {
            guard active.entry.options == requested else { throw ClusterPlanCommitmentError.confirmationMismatch }
            return try render(active.entry, options: options)
        }
        return try await preview(previous: previous, graph: graph, placements: placements, schedule: schedule, authority: authority,
                                 requested: requested, options: options)
    }

    private func preview(
        previous: ClusterInitialUpJournal.Entry, graph: ClusterReplicaActionGraph, placements: ClusterPlacementMap, schedule: ClusterDownReplicaSchedule,
        authority: ClusterWorkerRemovalAuthority, requested: ClusterInitialUpJournal.Options, options: LifecycleCLIOptions
    ) async throws -> CLIRunResult {
        let scheduleSHA256 = try schedule.sha256()
        let identity = try String(decoding: ControlPlaneCanonicalJSON.encode(requested), as: UTF8.self)
        let operation = try deterministicUUID(kind: "cluster-down-operation", identifier: "\(previous.operationUUID):\(scheduleSHA256):\(identity)")
        let offers = try previous.assignments.mapValues { binding in
            guard binding.generation < Int64.max else { throw ClusterAssignmentStateError.invalidBinding }
            let scope = "\(operation):\(binding.assignmentUUID)"
            return try ClusterAssignmentOffer(assignmentUUID: deterministicUUID(kind: "cluster-down-assignment", identifier: scope),
                projectUUID: binding.projectUUID, generation: binding.generation + 1,
                fencingToken: deterministicUUID(kind: "cluster-down-fence", identifier: scope), inputs: previous.inputs)
        }
        let generations = offers.mapValues(\.generation)
        var assignments: [UUID: ClusterAssignmentBinding] = [:]
        var leaves: [UUID: String] = [:]
        var controlIntent: OperationGroupRecord?
        for (node, offer) in offers.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            guard let prior = previous.assignments[node] else { throw ClusterAssignmentStateError.invalidBinding }
            if node == authority.controlNodeUUID {
                guard let controlEnvironment else { throw ClusterAssignmentStateError.invalidAuthority }
                let local = ClusterWorkerLifecyclePlanning(environment: controlEnvironment(requested.subject))
                let plan = try local.previewControlDown(options: controlOptions(requested), offer: offer, operationUUID: operation,
                    assignmentGenerations: generations, predecessor: prior, previousOperation: previous.operationUUID,
                    scheduleSHA256: scheduleSHA256, authority: authority)
                assignments[node] = try offer.confirmed(nodePlanSHA256: plan.planSHA256)
                controlIntent = try LifecycleSagaExecutor.acceptedWorkerIntent(plan)
                continue
            }
            let link = try dispatch.currentLink(node: node, authority: authority)
            let request = try ClusterWorkerPlanSliceRequest(targetNodeUUID: node, operationUUID: operation, offer: offer, command: .down,
                timeoutSeconds: requested.timeoutSeconds, parallelism: requested.parallelism, assignmentGenerations: generations,
                down: .init(predecessor: prior, previousOperationUUID: previous.operationUUID, scheduleSHA256: scheduleSHA256))
            let hash = try await link.session.planSlice(request, timeout: .seconds(10))
            guard try dispatch.currentLink(node: node, authority: authority).id == link.id else { throw ClusterAssignmentStateError.invalidAuthority }
            assignments[node] = try offer.confirmed(nodePlanSHA256: hash)
            leaves[node] = link.session.worker.certificateSHA256
        }
        let references = try assignments.map { node, binding in
            try ClusterNodePlanReference(nodeUUID: node, assignmentGeneration: binding.generation, nodePlanSHA256: binding.nodePlanSHA256)
        }
        let commitment = try ClusterPlanCommitment(nodePlans: references,
            crossNodeDependencyEdges: Array(graph.dependencies.filter { $0.dependent.nodeUUID != $0.prerequisite.nodeUUID }))
        let digest = commitment.clusterPlanSHA256
        let now = Date()
        let approval = Approval(previous: previous, operation: operation, options: requested, assignments: assignments,
                                leaves: leaves, controlIntent: controlIntent, publishedAt: now)
        approvals.withLock { active in
            active = active.filter { now.timeIntervalSince($0.value.publishedAt) < 600 }
            if active.count < 64 { active[digest] = approval }
        }
        guard approvals.withLock({ $0[digest] != nil }) else { throw ClusterAssignmentStateError.conflictingReplay }
        if options.output == .json {
            let preview = Preview(clusterPlanSHA256: digest, operationUUID: operation, placement: placements, nodePlans: commitment.nodePlans)
            return CLIRunResult(standardOutput: String(decoding: try ControlPlaneCanonicalJSON.encode(preview), as: UTF8.self) + "\n")
        }
        return CLIRunResult(standardOutput: renderText(digest: digest, nodes: [], options: options))
    }

    private func resume(
        _ active: ClusterInitialUpJournal.Teardown, previous: ClusterInitialUpJournal.Entry, graph: ClusterReplicaActionGraph,
        schedule: ClusterDownReplicaSchedule, authority: ClusterWorkerRemovalAuthority, operatorGeneration: Int?,
        requireAuthorization: @escaping @Sendable () throws -> Void
    ) async throws -> ClusterInitialUpJournal.Teardown {
        var progress = active
        let entry = active.entry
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
                if node == authority.controlNodeUUID {
                    let startedAt = ContinuousClock.now
                    guard let controlEnvironment, let manifestPath = entry.options.controlManifestPath else {
                        throw ClusterAssignmentStateError.invalidAuthority
                    }
                    let environment = controlEnvironment(entry.options.subject)
                    let local = ClusterWorkerLifecyclePlanning(environment: environment)
                    let down = ClusterControlDownWave(wave: .init(predecessor: prior, index: wave), schedule: schedule,
                        previousOperation: previous.operationUUID, manifestPath: manifestPath, operatorGeneration: operatorGeneration)
                    do {
                        let result = try await local.executeControlDown(options: controlOptions(entry.options, digest: binding.nodePlanSHA256),
                            binding: binding, operationUUID: entry.operationUUID, assignmentGenerations: generations, down: down,
                            authority: authority, authorize: requireAuthorization)
                        guard result.status == .succeeded || result.status == .alreadySucceeded || result.status == .interrupted else { continue }
                        progress = try await ClusterAssignedReadinessCollection(store: store, runtime: environment.runtimeAdapterForProvider)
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
                let request = try ClusterWorkerPlanSliceRequest(targetNodeUUID: node, operationUUID: entry.operationUUID, offer: offer, command: .down,
                    timeoutSeconds: entry.options.timeoutSeconds, parallelism: entry.options.parallelism, assignmentGenerations: generations,
                    down: .init(predecessor: prior, previousOperationUUID: previous.operationUUID, scheduleSHA256: scheduleSHA256, wave: wave))
                let targetsByID = Set(targets.map(\.placementID))
                let gates = try graph.lifecycleGates(for: node, projectUUID: entry.projectUUID, generations: generations, direction: .teardown)
                    .filter { targetsByID.contains($0.waitingPlacementID) }
                let link: DaemonClusterControlLinks.Link
                let observations: [ClusterDependencyFact]
                let startedAt = ContinuousClock.now
                do {
                    link = try dispatch.currentLink(node: node, authority: authority)
                    guard let dependencies = try await dependencyEvidence(gates, entry: entry, authority: authority,
                                                                           requireAuthorization: requireAuthorization) else { continue }
                    let participants = dependencies.sources + [link]
                    try requireAuthorization()
                    guard dispatch.links.areCurrent(participants), try Self.areFresh(dependencies.facts) else { continue }
                    let timeout = Duration.seconds(entry.options.timeoutSeconds)
                    var result = try await link.session.executeSlice(request, confirmation: binding.nodePlanSHA256, timeout: timeout)
                    try requireAuthorization()
                    if let wait = result.waitingPlacementID, targetsByID.contains(wait) {
                        guard !dependencies.facts.isEmpty, try await deliver(dependencies.facts, to: link, binding: binding,
                            operation: entry.operationUUID, participants: participants, requireAuthorization: requireAuthorization) else { continue }
                        try requireAuthorization()
                        guard dispatch.links.areCurrent(participants), try Self.areFresh(dependencies.facts) else { continue }
                        result = try await link.session.executeSlice(request, confirmation: binding.nodePlanSHA256, timeout: timeout)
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
                _ = try dispatch.links.recordIfCurrent(link) {
                    do { try link.session.requireUnfenced() }
                    catch ClusterEnrolledLinkError.unauthorizedPeer { return }
                    try requireAuthorization()
                    guard try Self.areFresh(observations) else { return }
                    progress = try journal.recordTeardownReceipt(operation: entry.operationUUID, wave: wave, node: node, binding: binding,
                        placements: targetsByID, leaf: link.session.worker.certificateSHA256, schedule: schedule, authority: authority,
                        operatorGeneration: operatorGeneration,
                        latencyMilliseconds: DaemonClusterWorkerLifecycleDispatch.assignmentLatency(since: startedAt))
                }
            }
            guard progress.nextWave > wave else { return progress }
        }
        return progress
    }

    private func controlOptions(_ options: ClusterInitialUpJournal.Options, digest: String? = nil) throws -> LifecycleCLIOptions {
        guard let path = options.controlManifestPath else { throw ClusterAssignmentStateError.invalidBinding }
        return LifecycleCLIOptions(command: .down, manifestPath: path, confirmationPlanSHA256: digest, dryRun: digest == nil,
                                   timeoutSeconds: options.timeoutSeconds, parallelism: options.parallelism)
    }

    private func dependencyEvidence(
        _ gates: [ClusterLifecycleDependencyGate], entry: ClusterInitialUpJournal.Entry, authority: ClusterWorkerRemovalAuthority,
        requireAuthorization: @Sendable () throws -> Void
    ) async throws -> (facts: [ClusterDependencyFact], sources: [DaemonClusterControlLinks.Link])? {
        let targets = Dictionary(grouping: Set(gates.map(\.required)), by: \.nodeUUID)
        var facts: [ClusterDependencyFact] = []
        var sources: [DaemonClusterControlLinks.Link] = []
        for (source, requested) in targets.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            guard let sourceBinding = entry.assignments[source] else { throw ClusterAssignmentStateError.invalidBinding }
            let sourceLink = try dispatch.currentLink(node: source, authority: authority)
            let observed = try await collect(requested, from: sourceLink, binding: sourceBinding, operation: entry.operationUUID,
                                             requireAuthorization: requireAuthorization)
            guard try dispatch.currentLink(node: source, authority: authority).id == sourceLink.id else { return nil }
            sources.append(sourceLink)
            facts.append(contentsOf: observed)
        }
        let byTarget = Dictionary(uniqueKeysWithValues: facts.map { ($0.target, $0) })
        guard try gates.allSatisfy({ gate in
            guard let fact = byTarget[gate.required] else { return false }
            return try gate.matches(fact, operationUUID: entry.operationUUID)
        }) else { return nil }
        return (facts, sources)
    }

    private func deliver(
        _ facts: [ClusterDependencyFact], to link: DaemonClusterControlLinks.Link, binding: ClusterAssignmentBinding,
        operation: UUID, participants: [DaemonClusterControlLinks.Link], requireAuthorization: @Sendable () throws -> Void
    ) async throws -> Bool {
        for offset in stride(from: 0, to: facts.count, by: 256) {
            try requireAuthorization()
            guard dispatch.links.areCurrent(participants), try Self.areFresh(facts) else { return false }
            try await link.session.deliverReadiness(.init(targetNodeUUID: link.target.nodeUUID, operationUUID: operation,
                binding: binding, facts: Array(facts[offset..<min(offset + 256, facts.count)])), timeout: .seconds(5))
        }
        return true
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
            facts += try await link.session.collectReadiness(.init(targetNodeUUID: link.target.nodeUUID, operationUUID: operation,
                binding: binding, targets: Array(sorted[offset..<min(offset + 256, sorted.count)])), timeout: .seconds(40))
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
        ["down", options.manifestPath, "--cluster", "--confirm-plan", digest, "--timeout", String(options.timeoutSeconds),
         "--parallelism", String(options.parallelism)]
    }

    private func renderText(digest: String, nodes: [Output.Node], options: LifecycleCLIOptions) -> String {
        let path = "'" + options.manifestPath.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let retry = "hostwright down \(path) " + retryArguments(digest: digest, options: options).dropFirst(2).joined(separator: " ")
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
