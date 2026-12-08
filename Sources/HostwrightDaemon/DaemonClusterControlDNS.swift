import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightManifest
import HostwrightReconciler
import HostwrightState

struct DaemonClusterControlDNS: Sendable {
    let store: SQLiteStateStore
    let dispatch: DaemonClusterWorkerLifecycleDispatch
    let authorization: DaemonClusterInitialUpAuthorization
    let environment: @Sendable (String) -> CLIEnvironment

    func run() async {
        await DaemonClusterRecoveryLoop.run { try await sweep(after: $0) }
    }

    private func sweep(after cursor: UUID?) async throws -> UUID? {
        guard let authority = try dispatch.repository.controlAuthority() else { return nil }
        let page = try ClusterInitialUpJournal(store: store).controlDNSProjects(after: cursor)
        for project in page.projects {
            do {
                try Task.checkCancellation()
                try await refresh(project: project, authority: authority)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
            }
        }
        return page.hasMore ? page.projects.last : nil
    }

    private func refresh(project: UUID, authority: ClusterWorkerRemovalAuthority) async throws {
        let journal = ClusterInitialUpJournal(store: store)
        guard let entry = try journal.load(project: project), entry.options.matches(authority),
              entry.options.controlManifestPath != nil, entry.outcomes[authority.controlNodeUUID]?.status == .executed,
              try !journal.hasTeardown(project: project) else { return }
        let manifest = try ManifestValidator.validated(entry.inputs.canonicalManifest)
        let gatewayServices = Set(manifest.services.filter { service in
            service.publishedPorts.contains { $0.protocolName == .tcp && $0.containerPortRange.upperBound >= 1_024 }
        }.map(\.name))
        let ingressServices = Set(manifest.ingress.values.flatMap { $0.routes.map(\.targetService) })
        let exposed = gatewayServices.union(ingressServices)
        let placement = try ClusterSupersededStopPlan.placementMap(entry.inputs, project: project)
        let remote = placement.replicas.filter { $0.nodeUUID != authority.controlNodeUUID && exposed.contains($0.serviceName) }
        guard !remote.isEmpty else { return }
        _ = try authorization.require(entry)
        let (facts, observedLinks) = try await readyFacts(remote, entry: entry, authority: authority)
        let accepted = facts.filter { Self.isReady($0, now: Date()) }
        let authorize: @Sendable () throws -> Void = {
            try Task.checkCancellation()
            _ = try authorization.require(entry)
            let now = Date()
            guard accepted.allSatisfy({ Self.isReady($0, now: now) }) else { throw ClusterAssignmentStateError.staleAssignment }
            try Self.requireCurrentSources(observedLinks, dispatch: dispatch, authority: authority)
        }
        try await ClusterWorkerLifecyclePlanning(environment: environment(entry.options.subject)).refreshControlGatewayDNS(
            entry: entry, authority: authority, ready: Set(accepted.map { $0.target.placementID }), authorize: authorize
        )
    }

    private func readyFacts(
        _ replicas: [ClusterReplicaPlacement], entry: ClusterInitialUpJournal.Entry, authority: ClusterWorkerRemovalAuthority
    ) async throws -> ([ClusterDependencyFact], [DaemonClusterControlLinks.Link]) {
        var facts: [ClusterDependencyFact] = []
        var links: [DaemonClusterControlLinks.Link] = []
        let grouped = Dictionary(grouping: replicas, by: \.nodeUUID)
        for node in grouped.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            try Task.checkCancellation()
            guard entry.outcomes[node]?.status == .executed, let binding = entry.assignments[node],
                  let link = try? dispatch.currentLink(node: node, authority: authority) else { continue }
            let targets = try grouped[node, default: []].map { replica in
                guard let placementID = UUID(uuidString: replica.placementID(projectUUID: entry.projectUUID)) else {
                    throw ClusterAssignmentStateError.invalidBinding
                }
                return try ClusterDependencyTarget(projectUUID: entry.projectUUID, nodeUUID: node, placementID: placementID,
                    placementEpoch: replica.epoch, assignmentGeneration: binding.generation)
            }
            var sampled: [ClusterDependencyFact] = []
            for start in stride(from: 0, to: targets.count, by: 256) {
                let batch = Array(targets[start..<min(start + 256, targets.count)])
                let request = ClusterWorkerReadinessCollection(targetNodeUUID: node, operationUUID: entry.operationUUID,
                    binding: binding, targets: batch)
                do {
                    _ = try authorization.require(entry)
                    sampled += try await dispatch.collectReadiness(request, on: link, timeout: .seconds(4))
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    try Task.checkCancellation()
                }
            }
            if !sampled.isEmpty, (try? Self.requireCurrentSources([link], dispatch: dispatch, authority: authority)) != nil {
                facts += sampled
                links.append(link)
            }
        }
        return (facts, links)
    }

    static func requireCurrentSources(
        _ sources: [DaemonClusterControlLinks.Link], dispatch: DaemonClusterWorkerLifecycleDispatch,
        authority: ClusterWorkerRemovalAuthority
    ) throws {
        guard try dispatch.repository.controlAuthority() == authority, dispatch.links.areCurrent(sources) else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        for source in sources {
            try dispatch.repository.requireActiveWorker(source.target.nodeUUID, authority: authority,
                presentedLeaf: .server(source.session.worker.certificateSHA256))
        }
    }

    static func isReady(_ fact: ClusterDependencyFact, now: Date) -> Bool {
        let time = Int64(now.timeIntervalSince1970 * 1_000)
        return fact.state == .ready && fact.resourceUUID != nil
            && fact.observedAtMilliseconds >= time - ClusterDependencyFactRepository.maximumReadyAgeMilliseconds
            && fact.observedAtMilliseconds <= time + ClusterDependencyFactRepository.maximumClockLeadMilliseconds
    }
}
