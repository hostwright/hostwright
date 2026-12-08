import Foundation
import HostwrightCluster
import HostwrightControlPlane
import HostwrightManifest
import HostwrightReconciler
import HostwrightRuntime
import HostwrightState

struct DaemonClusterGatewayReadiness: Sendable {
    private struct Observation: Sendable {
        let placement: UUID
        let link: DaemonClusterControlLinks.Link?
        let expiresAt: ContinuousClock.Instant
    }

    let store: SQLiteStateStore
    let links: DaemonClusterControlLinks
    let auditRecorder: (any ControlSecurityAuditRecording)?
    let controlRuntime: (@Sendable (RuntimeProviderID) throws -> any RuntimeAdapter)?

    init(
        store: SQLiteStateStore, links: DaemonClusterControlLinks, auditRecorder: (any ControlSecurityAuditRecording)? = nil,
        controlRuntime: (@Sendable (RuntimeProviderID) throws -> any RuntimeAdapter)? = nil
    ) {
        self.store = store
        self.links = links
        self.auditRecorder = auditRecorder
        self.controlRuntime = controlRuntime
    }

    func run() async {
        let membership = ClusterWorkerRemovalRepository(store: store)
        let journal = ClusterInitialUpJournal(store: store)
        var cursor: UUID?
        var sequence: UInt64 = 0
        while !Task.isCancelled {
            do {
                guard let authority = try membership.controlAuthority() else {
                    cursor = nil
                    try await Task.sleep(for: .seconds(4))
                    continue
                }
                let projects = try journal.deployedProjects(after: cursor, authority: authority)
                for project in projects {
                    try Task.checkCancellation()
                    guard sequence < UInt64.max else { return }
                    sequence += 1
                    do {
                        try await publish(project: project, authority: authority, sequence: sequence)
                    } catch is CancellationError {
                        return
                    } catch {}
                }
                cursor = projects.count == 8 ? projects.last : nil
                try await Task.sleep(for: cursor == nil ? .seconds(4) : .milliseconds(25))
            } catch {
                cursor = nil
                do { try await Task.sleep(for: .seconds(4)) }
                catch { return }
            }
        }
    }

    func publish(project: UUID, authority: ClusterWorkerRemovalAuthority, sequence: UInt64) async throws {
        let journal = ClusterInitialUpJournal(store: store)
        guard let operation = try journal.projectStatus(project: project, authority: authority), operation.operationKind == "up" else { return }
        let placement = try ClusterSupersededStopPlan.placementMap(operation.inputs, project: project)
        let manifest = try ManifestValidator.validated(operation.inputs.canonicalManifest)
        let services = Set(manifest.services.filter { service in
            service.publishedPorts.contains { $0.protocolName == .tcp && $0.containerPortRange.upperBound >= 1_024 }
        }.map(\.name))
        let published = placement.replicas.filter { services.contains($0.serviceName) }
        guard !published.isEmpty, published.count <= 512 else { return }
        let replicas = Dictionary(grouping: published, by: \.nodeUUID)
        let dispatch = DaemonClusterWorkerLifecycleDispatch(repository: .init(store: store), links: links)
        let subject = authority.controlNodeUUID.uuidString.lowercased()
        let deployed = operation.nodes.keys.filter { operation.nodes[$0]?.outcome == .executed }
        let workerLinks = deployed.compactMap { try? dispatch.currentLink(node: $0, authority: authority) }
        let observations = await withTaskGroup(of: [Observation].self) { tasks in
            let controlNode = authority.controlNodeUUID
            if let controlRuntime, let assignment = operation.nodes[controlNode], assignment.outcome == .executed,
               let placed = replicas[controlNode], placed.count <= 256 {
                tasks.addTask {
                    do {
                        let targets = try Self.targets(placed, project: project, generation: assignment.binding.generation)
                        let collector = ClusterAssignedReadinessCollection(store: store, runtime: controlRuntime)
                        let facts = try await collector.collectControlUp(targets, binding: assignment.binding,
                            operation: assignment.operation, authority: authority) {
                            try Task.checkCancellation()
                            guard try journal.projectStatus(project: project, authority: authority) == operation else {
                                throw ClusterAssignmentStateError.staleAssignment
                            }
                        }
                        return try Self.readyObservations(facts, link: nil)
                    } catch { return [] }
                }
            }
            for link in workerLinks {
                let node = link.target.nodeUUID
                guard let assignment = operation.nodes[node], let placed = replicas[node], !placed.isEmpty,
                      placed.count <= 256 else { continue }
                tasks.addTask {
                    do {
                        let targets = try Self.targets(placed, project: project, generation: assignment.binding.generation)
                        let request = ClusterWorkerReadinessCollection(
                            targetNodeUUID: node, operationUUID: assignment.operation, binding: assignment.binding, targets: targets
                        )
                        let facts = try await link.session.collectReadiness(
                            request, timeout: .seconds(5), recorder: auditRecorder, subject: subject
                        ) {
                            try Task.checkCancellation()
                            guard try dispatch.currentLink(node: node, authority: authority).id == link.id,
                                  try journal.projectStatus(project: project, authority: authority) == operation else {
                                throw ClusterAssignmentStateError.staleAssignment
                            }
                        }
                        guard links.areCurrent([link]) else { return [] }
                        return try Self.readyObservations(facts, link: link)
                    } catch { return [] }
                }
            }
            var observed: [Observation] = []
            for await batch in tasks { observed.append(contentsOf: batch) }
            return observed
        }
        try Task.checkCancellation()
        guard try journal.projectStatus(project: project, authority: authority) == operation else { return }
        await withTaskGroup(of: Void.self) { tasks in
            for destination in workerLinks {
                let node = destination.target.nodeUUID
                guard let assignment = operation.nodes[node] else { continue }
                tasks.addTask {
                    let now = ContinuousClock.now
                    let ready = observations.filter {
                        $0.expiresAt > now && ($0.link.map { $0.id != destination.id && links.areCurrent([$0]) } ?? true)
                    }
                    let expiry = ready.map(\.expiresAt).min() ?? now + .seconds(10)
                    let remaining = Int64((now.duration(to: expiry) / .milliseconds(1)).rounded(.down)) - 3_000
                    guard remaining > 0 else { return }
                    let update = ClusterGatewayReadinessUpdate(
                        targetNodeUUID: node, operationUUID: assignment.operation, binding: assignment.binding,
                        sequence: sequence, validForMilliseconds: remaining, placements: Set(ready.map(\.placement))
                    )
                    do {
                        try await destination.session.publishGatewayReadiness(update, timeout: .seconds(3),
                            recorder: auditRecorder, subject: subject) {
                            try Task.checkCancellation()
                            let required = [destination] + ready.compactMap(\.link)
                            guard ContinuousClock.now < expiry,
                                  links.areCurrent(required),
                                  try journal.projectStatus(project: project, authority: authority) == operation else {
                                throw ClusterEnrolledLinkError.unauthorizedPeer
                            }
                            for link in required {
                                guard try dispatch.currentLink(node: link.target.nodeUUID, authority: authority).id == link.id else {
                                    throw ClusterEnrolledLinkError.unauthorizedPeer
                                }
                            }
                        }
                    } catch {}
                }
            }
        }
    }

    private static func targets(_ replicas: [ClusterReplicaPlacement], project: UUID, generation: Int64) throws -> [ClusterDependencyTarget] {
        try replicas.map { replica in
            guard let id = UUID(uuidString: replica.placementID(projectUUID: project)) else {
                throw ClusterAssignmentStateError.invalidBinding
            }
            return try ClusterDependencyTarget(projectUUID: project, nodeUUID: replica.nodeUUID, placementID: id,
                                               placementEpoch: replica.epoch, assignmentGeneration: generation)
        }
    }

    private static func readyObservations(
        _ facts: [ClusterDependencyFact], link: DaemonClusterControlLinks.Link?
    ) throws -> [Observation] {
        let observed = ContinuousClock.now
        let wallTime = try Int64(ClusterEnrolledLinkHandshake.milliseconds())
        return facts.compactMap { fact in
            guard fact.state == .ready, fact.resourceUUID != nil, fact.observedAtMilliseconds <= wallTime else { return nil }
            let remaining = ClusterDependencyFactRepository.maximumReadyAgeMilliseconds - (wallTime - fact.observedAtMilliseconds)
            guard remaining > 0 else { return nil }
            return Observation(placement: fact.target.placementID, link: link, expiresAt: observed + .milliseconds(remaining))
        }
    }
}
