import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightReconciler
import HostwrightState

extension DaemonClusterRemoveCommand {
    private typealias Node = ClusterInitialUpJournal.RemovalPlan.Node
    private typealias Evidence = DaemonClusterWorkerLifecycleDispatch.DependencyEvidence

    func resume(
        _ saved: ClusterInitialUpJournal.Removal, down: ClusterInitialUpJournal.Teardown, graph: ClusterReplicaActionGraph,
        schedule: ClusterDownReplicaSchedule, authority: ClusterWorkerRemovalAuthority, authorize: @escaping @Sendable () throws -> Void
    ) async throws -> ClusterInitialUpJournal.Removal {
        let removal = ClusterControlRemoval(plan: saved.plan, schedule: schedule)
        let nodes = Dictionary(uniqueKeysWithValues: saved.plan.nodes.map { ($0.nodeUUID, $0) })
        let generations = nodes.mapValues(\.binding.generation)
        let gates = try nodes.mapValues {
            try graph.lifecycleGates(for: $0.nodeUUID, projectUUID: saved.plan.projectUUID, generations: generations,
                                     direction: .teardown, requireRemoteRemoval: true)
        }
        let placements = Dictionary(grouping: schedule.waves.joined(), by: \.nodeUUID)
        let requireCurrent: @Sendable () throws -> Void = { [journal] in
            try authorize()
            guard try journal.loadRemoval(project: saved.plan.projectUUID, schedule: schedule, authority: authority)?.plan == saved.plan else {
                throw ClusterAssignmentStateError.staleAssignment
            }
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(saved.plan.options.timeoutSeconds))
        var progress = saved
        var observed: Set<UUID> = []
        var unavailable: Set<UUID> = []
        for _ in 0...schedule.waves.count {
            let before = observed
            for node in saved.plan.nodes where !progress.completedNodes.contains(node.nodeUUID) && !unavailable.contains(node.nodeUUID) {
                try requireCurrent()
                guard ContinuousClock.now < deadline else { return progress }
                guard let localPlacements = placements[node.nodeUUID], let nodeGates = gates[node.nodeUUID] else {
                    throw ClusterAssignmentStateError.invalidBinding
                }
                let targets = try localPlacements.map {
                    try ClusterDependencyTarget(projectUUID: saved.plan.projectUUID, nodeUUID: node.nodeUUID,
                        placementID: $0.placementID, placementEpoch: $0.epoch, assignmentGeneration: node.binding.generation)
                }
                let evidence = try await dependencyEvidence(nodeGates, nodes: nodes, removal: removal, authority: authority,
                                                             authorize: requireCurrent)
                let startedAt = ContinuousClock.now
                do {
                    if node.nodeUUID == authority.controlNodeUUID {
                        guard let controlEnvironment else { throw ClusterAssignmentStateError.invalidAuthority }
                        let planner = ClusterWorkerLifecyclePlanning(environment: controlEnvironment(saved.plan.options.subject))
                        let controlEvidence = try evidence.controlEvidence(dispatch: dispatch, authority: authority, authorize: requireCurrent)
                        let result = try await planner.executeControlRemoval(
                            options: controlOptions(saved.plan.options, confirmation: node.binding.nodePlanSHA256),
                            removal: removal, authority: authority, controlEvidence: controlEvidence, authorize: requireCurrent
                        )
                        let facts = try await collect(targets, from: node, on: nil, removal: removal, authority: authority, authorize: requireCurrent)
                        observed.formUnion(facts.filter { $0.state == .removed }.map(\.target.placementID))
                        if result.status == .succeeded || result.status == .alreadySucceeded, try verifiedAbsence(facts) {
                            try controlEvidence.requireCurrent()
                            try dispatch.links.recordIfCurrent(requiring: evidence.sources) {
                                try requireCurrent()
                                guard try verifiedAbsence(facts) else { return }
                                progress = try journal.recordRemovalReceipt(saved.plan, node: node, schedule: schedule, authority: authority,
                                    requiringWorkers: Set(evidence.sources.map { $0.target.nodeUUID }),
                                    latencyMilliseconds: DaemonClusterWorkerLifecycleDispatch.assignmentLatency(since: startedAt))
                            }
                        }
                        continue
                    }
                    let link = try currentLink(node, authority: authority)
                    let sourceIDs = Set(nodeGates.map(\.required.nodeUUID)).subtracting([authority.controlNodeUUID])
                    let requiredSources = try sourceIDs.map { sourceID in
                        guard let source = nodes[sourceID] else { throw ClusterAssignmentStateError.invalidBinding }
                        return try currentLink(source, authority: authority)
                    }
                    let participants = evidence.sources + requiredSources
                    let requireLinks: @Sendable () throws -> Void = { [dispatch] in
                        try requireCurrent()
                        guard dispatch.links.areCurrent(participants + [link]) else { throw ClusterAssignmentStateError.invalidAuthority }
                        try dispatch.requireEnrolledWorkers(participants + [link], authority: authority)
                    }
                    let binding = node.binding
                    let offer = try ClusterAssignmentOffer(assignmentUUID: binding.assignmentUUID, projectUUID: binding.projectUUID,
                        generation: binding.generation, fencingToken: binding.fencingToken, inputs: down.entry.inputs)
                    let request = try workerRequest(node.nodeUUID, offer: offer, operation: saved.plan.operationUUID,
                        options: saved.plan.options, generations: generations, down: down, cleanup: saved.plan.purpose == .cleanup)
                    var result = try await dispatch.executeRemoteSlice(request, on: link, confirmation: binding.nodePlanSHA256,
                        timeout: .seconds(saved.plan.options.timeoutSeconds), subject: saved.plan.options.subject, authorize: requireLinks)
                    if let waiting = result.waitingPlacementID {
                        let waitingGates = nodeGates.filter { $0.waitingPlacementID == waiting }
                        guard !waitingGates.isEmpty else { throw ClusterAssignmentStateError.invalidBinding }
                        if try evidence.satisfies(waitingGates, operation: saved.plan.operationUUID) {
                            try await deliver(evidence.facts, to: node, on: link, removal: removal, authorize: requireLinks)
                            result = try await dispatch.executeRemoteSlice(request, on: link, confirmation: binding.nodePlanSHA256,
                                timeout: .seconds(saved.plan.options.timeoutSeconds), subject: saved.plan.options.subject, authorize: requireLinks)
                        }
                    }
                    let facts = try await collect(targets, from: node, on: link, removal: removal, authority: authority, authorize: requireLinks)
                    try requireLinks()
                    observed.formUnion(facts.filter { $0.state == .removed }.map(\.target.placementID))
                    if result.status == .succeeded || result.status == .alreadySucceeded, try verifiedAbsence(facts) {
                        _ = try dispatch.links.recordIfCurrent(link, requiring: participants) {
                            try link.session.requireUnfenced()
                            try requireCurrent()
                            try dispatch.requireEnrolledWorkers(participants + [link], authority: authority)
                            guard try verifiedAbsence(facts) else { return }
                            progress = try journal.recordRemovalReceipt(saved.plan, node: node, schedule: schedule, authority: authority,
                                requiringWorkers: Set(participants.map { $0.target.nodeUUID }),
                                latencyMilliseconds: DaemonClusterWorkerLifecycleDispatch.assignmentLatency(since: startedAt))
                        }
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    try requireCurrent()
                    unavailable.insert(node.nodeUUID)
                }
            }
            guard observed != before, progress.completedNodes.count < saved.plan.nodes.count else { break }
        }
        return progress
    }

    private func verifiedAbsence(_ facts: [ClusterDependencyFact]) throws -> Bool {
        guard !facts.isEmpty, let now = Int64(exactly: try ClusterEnrolledLinkHandshake.milliseconds()) else { return false }
        let oldest = now - ClusterDependencyFactRepository.maximumReadyAgeMilliseconds
        let latest = now + ClusterDependencyFactRepository.maximumClockLeadMilliseconds
        return facts.allSatisfy { $0.state == .removed && (oldest...latest).contains($0.observedAtMilliseconds) }
    }

    private func dependencyEvidence(
        _ gates: [ClusterLifecycleDependencyGate], nodes: [UUID: Node], removal: ClusterControlRemoval,
        authority: ClusterWorkerRemovalAuthority, authorize: @escaping @Sendable () throws -> Void
    ) async throws -> Evidence {
        let requested = Dictionary(grouping: Set(gates.map(\.required)), by: \.nodeUUID)
        var facts: [ClusterDependencyFact] = []
        var sources: [DaemonClusterControlLinks.Link] = []
        for (nodeID, targets) in requested.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            guard let node = nodes[nodeID] else { throw ClusterAssignmentStateError.invalidBinding }
            do {
                let link = try nodeID == authority.controlNodeUUID ? nil : currentLink(node, authority: authority)
                let available = try await collect(targets, from: node, on: link, removal: removal, authority: authority, authorize: authorize)
                    .filter { $0.state == .removed }
                try authorize()
                if let link {
                    guard try currentLink(node, authority: authority).id == link.id else { continue }
                    if !available.isEmpty { sources.append(link) }
                }
                facts += available
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try authorize()
            }
        }
        return Evidence(facts: facts, sources: sources)
    }

    private func collect(
        _ targets: [ClusterDependencyTarget], from node: Node, on link: DaemonClusterControlLinks.Link?,
        removal: ClusterControlRemoval, authority: ClusterWorkerRemovalAuthority, authorize: @escaping @Sendable () throws -> Void
    ) async throws -> [ClusterDependencyFact] {
        let ordered = targets.sorted { $0.placementID.uuidString < $1.placementID.uuidString }
        var facts: [ClusterDependencyFact] = []
        for offset in stride(from: 0, to: ordered.count, by: 256) {
            try authorize()
            let page = Array(ordered[offset..<min(offset + 256, ordered.count)])
            if let link {
                let request = try ClusterWorkerReadinessCollection(targetNodeUUID: node.nodeUUID, operationUUID: removal.plan.operationUUID,
                    binding: node.binding, targets: page)
                facts += try await dispatch.collectReadiness(request, on: link, timeout: .seconds(removal.plan.options.timeoutSeconds), authorize: authorize)
            } else {
                guard let controlEnvironment else { throw ClusterAssignmentStateError.invalidAuthority }
                let environment = controlEnvironment(removal.plan.options.subject)
                facts += try await ClusterAssignedReadinessCollection(store: store, runtime: environment.runtimeAdapterForProvider,
                    allowRecordingInventory: environment.clusterWorkerResetRuntimeMode.allowsRecordingInventory)
                    .collectControlRemoval(page, binding: node.binding, removal: removal, authority: authority, authorize: authorize)
            }
        }
        try authorize()
        return facts
    }

    private func deliver(
        _ facts: [ClusterDependencyFact], to node: Node, on link: DaemonClusterControlLinks.Link,
        removal: ClusterControlRemoval, authorize: @escaping @Sendable () throws -> Void
    ) async throws {
        let ordered = facts.sorted { $0.target.placementID.uuidString < $1.target.placementID.uuidString }
        for offset in stride(from: 0, to: ordered.count, by: 256) {
            try authorize()
            let page = Array(ordered[offset..<min(offset + 256, ordered.count)])
            try await dispatch.deliverReadiness(.init(targetNodeUUID: node.nodeUUID, operationUUID: removal.plan.operationUUID,
                binding: node.binding, facts: page), on: link, timeout: .seconds(removal.plan.options.timeoutSeconds), authorize: authorize)
        }
        try authorize()
    }
}
