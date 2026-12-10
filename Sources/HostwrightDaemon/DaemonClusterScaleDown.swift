import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightControlPlane
import HostwrightCore
import HostwrightManifest
import HostwrightReconciler
import HostwrightState

struct DaemonClusterScaleDown: Sendable {
    private struct Output: Encodable {
        struct Node: Encodable {
            struct Outcome: Encodable { let status: String }
            let nodeUUID: UUID
            let outcome: Outcome
        }
        let clusterPlanSHA256: String
        let operationUUID: UUID
        let projectUUID: UUID
        let manifestSHA256: String?
        let nodes: [Node]
        let retryArguments: [String]?
    }

    private typealias Fence = DaemonClusterInitialUpAuthorization.OperatorFence

    let store: SQLiteStateStore
    let dispatch: DaemonClusterWorkerLifecycleDispatch
    let authorization: DaemonClusterInitialUpAuthorization?
    let controlEnvironment: (@Sendable (String) -> CLIEnvironment)?
    private var journal: ClusterInitialUpJournal { .init(store: store) }

    func runIfNeeded(
        _ options: LifecycleCLIOptions, project: UUID, desired: HostwrightManifest, canonical: String,
        subject: String, caller: ClusterLifecycleCaller?
    ) async throws -> CLIRunResult? {
        guard let previous = try journal.load(project: project),
              let authority = try dispatch.repository.controlAuthority() else { return nil }
        let approved = options.confirmationPlanSHA256
        let existing = try approved.flatMap { try journal.loadScaleDown(project: project, confirmation: $0, authority: authority) }
        guard existing != nil || canonical != previous.inputs.canonicalManifest else { return nil }
        guard let authorization, caller?.actor.identifier == subject else { throw ClusterAssignmentStateError.invalidAuthority }
        let operatorFence = try authorization.scaleDownFence(options, project: project, caller: caller)
        try operatorFence.validate()
        let path = try daemonClusterControlManifestPath(options.manifestPath, caller: caller)
        if let existing {
            return try await StateUpgradeService(store: store).withSerializedLifecycleMutation {
                guard let current = try journal.loadScaleDown(project: project, confirmation: existing.entry.planSHA256, authority: authority),
                      current.entry.operationUUID == existing.entry.operationUUID, current.entry.options.subject == subject,
                      current.operatorGeneration == operatorFence.generation, current.entry.options.timeoutSeconds == options.timeoutSeconds,
                      current.entry.options.parallelism == options.parallelism, current.entry.options.sourceManifestPath == path,
                      current.entry.inputs.canonicalManifest == canonical,
                      (current.entry.options.runtimeProvider ?? .automatic) == options.runtimeProvider else {
                    throw ClusterPlanCommitmentError.confirmationMismatch
                }
                if current.completed { return try render(current.entry, options: options, isPreview: false) }
                guard let active = try journal.load(project: project), active.operationUUID == current.previousOperation else {
                    throw ClusterAssignmentStateError.staleAssignment
                }
                return try await execute(current, previous: active, options: options, authority: authority, operatorFence: operatorFence)
            }
        }
        let oldManifest = try ManifestValidator.validated(previous.inputs.canonicalManifest)
        let oldPlacement = try ClusterSupersededStopPlan.placementMap(previous.inputs, project: project)
        guard let placement = try oldPlacement.scaleDown(from: oldManifest, to: desired, controlNodeUUID: authority.controlNodeUUID) else {
            return nil
        }
        guard previous.options.matches(authority), previous.options.subject == subject,
              (previous.options.runtimeProvider ?? .automatic) == options.runtimeProvider,
              previous.outcomes.values.allSatisfy({ $0.status == .executed }),
              try !journal.hasTeardown(project: project), try !journal.hasUnsettledDisruptions(project: project) else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        let inputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: canonical,
            canonicalPlacementMapJSON: String(decoding: ControlPlaneCanonicalJSON.encode(placement), as: UTF8.self))
        let operation = Self.operation(previous: previous, inputs: inputs, timeoutSeconds: options.timeoutSeconds,
                                       parallelism: options.parallelism, path: path)
        let edges = try Self.retirementEdges(previous: previous, inputs: inputs, authority: authority)
        let nodes = try Self.nodeOrder(previous: previous, inputs: inputs, edges: edges)
        let requirePreview: @Sendable () throws -> Void = {
            try Task.checkCancellation()
            try operatorFence.validate()
            guard try journal.load(project: project) == previous, try !journal.hasTeardown(project: project),
                  try !journal.hasUnsettledDisruptions(project: project) else { throw ClusterAssignmentStateError.staleAssignment }
        }
        var assignments: [UUID: ClusterAssignmentBinding] = [:]
        for node in nodes {
            try requirePreview()
            let generation = try journal.nextAssignmentGeneration(project: project, node: node, authority: authority)
            let identity = "\(operation.uuidString):\(node.uuidString):\(generation)"
            let offer = try ClusterAssignmentOffer(assignmentUUID: Self.uuid("cluster-scale-down-assignment", identity), projectUUID: project,
                generation: generation, fencingToken: Self.uuid("cluster-scale-down-fence", identity), inputs: inputs)
            let digest: String
            if node == authority.controlNodeUUID {
                let control = try controlScaleDown(for: subject)
                digest = try await control.preview(offer, operation: operation, previous: previous, timeoutSeconds: options.timeoutSeconds,
                    authority: authority, authorize: requirePreview).planSHA256
            } else {
                let request = try Self.request(node: node, operation: operation, offer: offer, previous: previous,
                                               timeoutSeconds: options.timeoutSeconds)
                let link = try dispatch.currentLink(node: node, authority: authority)
                digest = try await dispatch.planRemoteSlice(request, on: link, authority: authority, subject: subject,
                    timeout: .seconds(min(30, options.timeoutSeconds)), authorize: requirePreview)
            }
            assignments[node] = try offer.confirmed(nodePlanSHA256: digest)
        }
        try requirePreview()
        let references = try assignments.map { node, binding in
            try ClusterNodePlanReference(nodeUUID: node, assignmentGeneration: binding.generation, nodePlanSHA256: binding.nodePlanSHA256)
        }
        let commitment = try ClusterPlanCommitment(nodePlans: references, crossNodeDependencyEdges: edges)
        let digest = commitment.clusterPlanSHA256
        let recovery = try approved.map { confirmation in
            try commitment.requireConfirmation(confirmation)
            return try authorization.capture(caller, subject: subject, project: project, digest: digest,
                timeoutSeconds: options.timeoutSeconds, parallelism: options.parallelism, runtimeProvider: options.runtimeProvider)
        }
        let operationOptions = ClusterInitialUpJournal.Options(authority: authority, subject: subject, timeoutSeconds: options.timeoutSeconds,
            parallelism: options.parallelism, recoveryAuthorization: recovery,
            controlManifestPath: placement.replicas.contains { $0.nodeUUID == authority.controlNodeUUID } ? path : nil,
            sourceManifestPath: path, runtimeProvider: previous.options.runtimeProvider)
        let plannedBindings = assignments
        if options.dryRun {
            return try render(digest: digest, operation: operation, project: project,
                              outcomes: plannedBindings.mapValues { _ in .init(status: .pending) }, options: options, isPreview: true)
        }
        return try await StateUpgradeService(store: store).withSerializedLifecycleMutation {
            try requirePreview()
            let saved = try journal.reserveScaleDown(operation: operation, previous: previous, planSHA256: digest, inputs: inputs,
                options: operationOptions, assignments: plannedBindings, authority: authority, operatorGeneration: operatorFence.generation)
            return try await execute(saved, previous: previous, options: options, authority: authority, operatorFence: operatorFence)
        }
    }

    private func execute(
        _ saved: ClusterInitialUpJournal.ScaleDown, previous: ClusterInitialUpJournal.Entry, options: LifecycleCLIOptions,
        authority: ClusterWorkerRemovalAuthority, operatorFence: Fence
    ) async throws -> CLIRunResult {
        let entry = saved.entry
        let edges = try Self.retirementEdges(previous: previous, inputs: entry.inputs, authority: authority)
        let nodes = try Self.nodeOrder(previous: previous, inputs: entry.inputs, edges: edges)
        let references = try entry.assignments.map { node, binding in
            try ClusterNodePlanReference(nodeUUID: node, assignmentGeneration: binding.generation, nodePlanSHA256: binding.nodePlanSHA256)
        }
        try ClusterPlanCommitment(nodePlans: references, crossNodeDependencyEdges: edges).requireConfirmation(entry.planSHA256)
        var current = saved
        let requireCurrent: @Sendable () throws -> Void = {
            try Task.checkCancellation()
            try operatorFence.validate()
            guard let authorization, try authorization.require(entry).command == .up,
                  try journal.load(project: entry.projectUUID) == previous else { throw ClusterAssignmentStateError.staleAssignment }
        }
        for node in nodes where current.entry.outcomes[node]?.status != .executed {
            try requireCurrent()
            let binding = try Self.binding(entry, node: node)
            let leaf: String?
            let started = ContinuousClock.now
            do {
                if node == authority.controlNodeUUID {
                    let control = try controlScaleDown(for: operatorFence.subject)
                    let receipt = try await control.execute(current, previous: previous, authority: authority, authorize: requireCurrent)
                    guard receipt.status == .succeeded || receipt.status == .alreadySucceeded else { break }
                    leaf = nil
                } else {
                    let offer = try ClusterAssignmentOffer(assignmentUUID: binding.assignmentUUID, projectUUID: entry.projectUUID,
                        generation: binding.generation, fencingToken: binding.fencingToken, inputs: entry.inputs)
                    let request = try Self.request(node: node, operation: entry.operationUUID, offer: offer, previous: previous,
                                                   timeoutSeconds: entry.options.timeoutSeconds)
                    let link = try dispatch.currentLink(node: node, authority: authority)
                    let receipt = try await dispatch.executeRemoteSlice(request, on: link, confirmation: binding.nodePlanSHA256,
                        timeout: .seconds(entry.options.timeoutSeconds), subject: operatorFence.subject, authorize: requireCurrent)
                    guard try dispatch.currentLink(node: node, authority: authority).id == link.id else { throw ClusterAssignmentStateError.staleAssignment }
                    guard receipt.status == .succeeded || receipt.status == .alreadySucceeded else { break }
                    leaf = link.session.worker.certificateSHA256
                }
            } catch is CancellationError { throw CancellationError() }
            catch {
                try requireCurrent()
                break
            }
            try requireCurrent()
            current = try journal.recordScaleDownReceipt(project: entry.projectUUID, confirmation: entry.planSHA256, operation: entry.operationUUID,
                node: node, binding: binding, leaf: leaf, authority: authority,
                latencyMilliseconds: UInt64(max(0, (started.duration(to: .now) / .milliseconds(1)).rounded(.down))))
        }
        return try render(current.entry, options: options, isPreview: false)
    }

    private func controlScaleDown(for subject: String) throws -> ClusterControlScaleDown {
        guard let controlEnvironment else { throw ClusterAssignmentStateError.invalidAuthority }
        return ClusterControlScaleDown(store: store, environment: controlEnvironment(subject))
    }

    private static func retirementEdges(
        previous: ClusterInitialUpJournal.Entry, inputs: ClusterAssignmentRecoveryInputs, authority: ClusterWorkerRemovalAuthority
    ) throws -> [ClusterPlanDependencyEdge] {
        let project = previous.projectUUID
        let old = try ClusterSupersededStopPlan.placementMap(previous.inputs, project: project)
        let retained = Set(try ClusterSupersededStopPlan.placementMap(inputs, project: project).replicas)
        let manifest = try ManifestValidator.validated(previous.inputs.canonicalManifest)
        return try ClusterReplicaActionGraph(manifest: manifest, placements: old, controlNodeUUID: authority.controlNodeUUID).dependencies.filter {
            $0.dependent.nodeUUID != $0.prerequisite.nodeUUID && !retained.contains($0.dependent) && !retained.contains($0.prerequisite)
        }.map { $0 }
    }

    private static func nodeOrder(
        previous: ClusterInitialUpJournal.Entry, inputs: ClusterAssignmentRecoveryInputs, edges: [ClusterPlanDependencyEdge]
    ) throws -> [UUID] {
        let project = previous.projectUUID
        let old = try ClusterSupersededStopPlan.placementMap(previous.inputs, project: project)
        let retained = Set(try ClusterSupersededStopPlan.placementMap(inputs, project: project).replicas)
        let retiring = Set(old.replicas.filter { !retained.contains($0) }.map(\.nodeUUID))
        let dependencies = Dictionary(grouping: edges, by: { $0.prerequisite.nodeUUID }).mapValues { Set($0.map(\.dependent.nodeUUID)) }
        var remaining = Set(previous.assignments.keys)
        var ordered: [UUID] = []
        while !remaining.isEmpty {
            let next = remaining.filter { dependencies[$0, default: []].isDisjoint(with: remaining) }.sorted { lhs, rhs in
                if retiring.contains(lhs) != retiring.contains(rhs) { return !retiring.contains(lhs) }
                return lhs.uuidString < rhs.uuidString
            }
            guard let node = next.first else { throw ClusterPlanCommitmentError.invalidDependencies }
            ordered.append(node)
            remaining.remove(node)
        }
        return ordered
    }

    private static func binding(_ entry: ClusterInitialUpJournal.Entry, node: UUID) throws -> ClusterAssignmentBinding {
        guard let binding = entry.assignments[node] else { throw ClusterAssignmentStateError.invalidBinding }
        return binding
    }

    private static func request(
        node: UUID, operation: UUID, offer: ClusterAssignmentOffer, previous: ClusterInitialUpJournal.Entry, timeoutSeconds: Int
    ) throws -> ClusterWorkerPlanSliceRequest {
        try .init(targetNodeUUID: node, operationUUID: operation, offer: offer, command: .stop, timeoutSeconds: timeoutSeconds,
            parallelism: 1, assignmentGenerations: [node: offer.generation], supersededStop: .init(
                predecessor: binding(previous, node: node), previousOperationUUID: previous.operationUUID, retiresLocalPlacements: true))
    }

    private static func operation(previous: ClusterInitialUpJournal.Entry, inputs: ClusterAssignmentRecoveryInputs,
                                  timeoutSeconds: Int, parallelism: Int, path: String) -> UUID {
        uuid("cluster-scale-down-operation", "\(previous.operationUUID):\(inputs.manifestSHA256):\(inputs.placementMapSHA256):\(timeoutSeconds):\(parallelism):\(path)")
    }

    private static func uuid(_ kind: String, _ identifier: String) -> UUID {
        UUID(uuidString: HostwrightResourceUUID.legacy(kind: kind, identifier: identifier))!
    }

    private func render(_ entry: ClusterInitialUpJournal.Entry, options: LifecycleCLIOptions, isPreview: Bool) throws -> CLIRunResult {
        try render(digest: entry.planSHA256, operation: entry.operationUUID, project: entry.projectUUID,
                   outcomes: entry.outcomes, options: options, isPreview: isPreview)
    }

    private func render(digest: String, operation: UUID, project: UUID, outcomes: [UUID: ClusterInitialUpJournal.Outcome],
                        options: LifecycleCLIOptions, isPreview: Bool) throws -> CLIRunResult {
        let nodes = outcomes.sorted { $0.key.uuidString < $1.key.uuidString }.map {
            Output.Node(nodeUUID: $0.key, outcome: .init(status: $0.value.status.rawValue))
        }
        let complete = outcomes.values.allSatisfy { $0.status == .executed }
        var retry = ["up", options.manifestPath, "--cluster", "--confirm-plan", digest,
                     "--timeout", String(options.timeoutSeconds), "--parallelism", String(options.parallelism)] + options.manifestPinArguments
        if options.runtimeProvider != .automatic { retry += ["--runtime-provider", options.runtimeProvider.rawValue] }
        if options.output == .json { retry.append("--json") }
        let output = Output(clusterPlanSHA256: digest, operationUUID: operation, projectUUID: project,
                            manifestSHA256: options.manifestSHA256, nodes: nodes, retryArguments: complete ? nil : retry)
        let text = if options.output == .json {
            String(decoding: try ControlPlaneCanonicalJSON.encode(output), as: UTF8.self) + "\n"
        } else {
            "Cluster scale-down plan \(digest)\n\(nodes.count { $0.outcome.status == "executed" })/\(nodes.count) nodes verified\n"
        }
        return .init(standardOutput: text, exitCode: (isPreview || complete ? CLIExitCode.success : CLIExitCode.partialFailure).rawValue)
    }
}
