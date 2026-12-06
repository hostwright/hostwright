import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightControlPlane
import HostwrightCore
import HostwrightManifest
import HostwrightReconciler
import HostwrightState

struct DaemonClusterDrainAdmission: Sendable {
    private struct Report: Encodable {
        struct HeldReplica: Encodable {
            let replica: ClusterReplicaPlacement
            let availableAfterDisruption: Int
            let minimumAvailable: Int
        }

        let kind = "node.drain.preview"
        let nodeUUID: UUID
        let projectUUID: UUID
        let operationUUID: UUID
        let admitted: [ClusterReplicaPlacement]
        let held: [HeldReplica]
        let statefulServices: [String]

        var blocked: Bool { !held.isEmpty || !statefulServices.isEmpty }

        init(node: UUID, entry: ClusterInitialUpJournal.Entry, wave: ClusterDisruptionWave? = nil, stateful: [String] = []) {
            nodeUUID = node
            projectUUID = entry.projectUUID
            operationUUID = entry.operationUUID
            admitted = wave?.admitted ?? []
            held = wave?.held.map {
                HeldReplica(replica: $0.replica, availableAfterDisruption: $0.availableAfterDisruption, minimumAvailable: $0.minimumAvailable)
            } ?? []
            statefulServices = stateful
        }
    }

    private let roster: ClusterNodeRepository
    private let journal: ClusterInitialUpJournal
    private let dispatch: DaemonClusterWorkerLifecycleDispatch

    init(store: SQLiteStateStore, links: DaemonClusterControlLinks) {
        roster = ClusterNodeRepository(store: store)
        journal = ClusterInitialUpJournal(store: store)
        dispatch = DaemonClusterWorkerLifecycleDispatch(repository: ClusterWorkerRemovalRepository(store: store), links: links)
    }

    func preview(project: UUID, node: UUID, output: CLIOutputFormat) async throws -> CLIRunResult {
        guard let authority = try dispatch.repository.controlAuthority(),
              let entry = try journal.load(project: project), entry.options.matches(authority),
              entry.assignments[node] != nil else {
            throw HostwrightDiagnostic(code: .daemonDenied, message: "The worker has no current assignment for this project.")
        }
        try requireCurrent(entry, node: node, authority: authority)
        let manifest = try ManifestValidator.validated(entry.inputs.canonicalManifest)
        let placement = try JSONDecoder().decode(ClusterPlacementMap.self, from: Data(entry.inputs.canonicalPlacementMapJSON.utf8))
        guard placement.projectUUID == project else { throw ClusterAssignmentStateError.invalidBinding }
        let candidates = placement.replicas.filter { $0.nodeUUID == node }
        guard !candidates.isEmpty else { throw ClusterAssignmentStateError.invalidBinding }
        let planner = try ClusterDisruptionPlanner(
            manifest: manifest, placements: placement, controlNodeUUID: authority.controlNodeUUID, mode: .drain(nodeUUID: node)
        )
        let withoutReadiness: ClusterDisruptionWave
        do {
            withoutReadiness = try planner.nextWave(
                orderedCandidates: candidates, freshAvailable: [], disruptionsInFlight: [], promotedReplacements: []
            )
        } catch ClusterDisruptionPlanningError.statefulDrainBlocked(let services) {
            return try render(Report(node: node, entry: entry, stateful: services), output: output)
        }
        guard let source = try? dispatch.currentLink(node: node, authority: authority) else {
            throw HostwrightDiagnostic(code: .daemonUnavailable, message: "Drain preview requires the source worker's current enrolled link.")
        }
        let wave: ClusterDisruptionWave
        if withoutReadiness.held.isEmpty {
            wave = withoutReadiness
        } else {
            let servicesThatNeedReadiness = Set(withoutReadiness.held.map(\.replica.serviceName))
            let surviving = placement.replicas.filter {
                $0.nodeUUID != node && servicesThatNeedReadiness.contains($0.serviceName)
            }
            let available = try await readyReplicas(surviving, entry: entry, authority: authority)
            wave = try planner.nextWave(
                orderedCandidates: candidates, freshAvailable: available, disruptionsInFlight: [], promotedReplacements: []
            )
        }
        try requireCurrent(entry, node: node, authority: authority)
        guard try dispatch.currentLink(node: node, authority: authority).id == source.id else {
            throw HostwrightDiagnostic(code: .daemonConflict, message: "The source worker reconnected during drain preview.")
        }
        return try render(Report(node: node, entry: entry, wave: wave), output: output)
    }

    private func requireCurrent(
        _ entry: ClusterInitialUpJournal.Entry, node: UUID, authority: ClusterWorkerRemovalAuthority
    ) throws {
        try Task.checkCancellation()
        guard let source = try roster.load(nameOrUUID: node.uuidString), source.role == .worker, source.cordoned else {
            throw HostwrightDiagnostic(code: .daemonConflict, message: "Cordon the selected worker before previewing a drain.")
        }
        guard entry.outcomes.values.allSatisfy({ $0.status == .executed }),
              try dispatch.repository.controlAuthority() == authority, try journal.load(project: entry.projectUUID) == entry,
              try !journal.hasTeardown(project: entry.projectUUID), try !journal.hasUnsettledDisruptions(project: entry.projectUUID) else {
            throw HostwrightDiagnostic(code: .daemonConflict, message: "Drain preview requires a completed project with no unsettled disruption.")
        }
    }

    private func readyReplicas(
        _ replicas: [ClusterReplicaPlacement], entry: ClusterInitialUpJournal.Entry, authority: ClusterWorkerRemovalAuthority
    ) async throws -> Set<ClusterReplicaPlacement> {
        var observations: [(ClusterReplicaPlacement, ClusterDependencyFact, UUID)] = []
        for (node, local) in Dictionary(grouping: replicas, by: \.nodeUUID) {
            try Task.checkCancellation()
            guard let binding = entry.assignments[node] else { throw ClusterAssignmentStateError.invalidBinding }
            let targets = try local.map { replica in
                guard let id = UUID(uuidString: replica.placementID(projectUUID: entry.projectUUID)) else {
                    throw ClusterAssignmentStateError.invalidBinding
                }
                return try ClusterDependencyTarget(
                    projectUUID: entry.projectUUID, nodeUUID: node, placementID: id,
                    placementEpoch: replica.epoch, assignmentGeneration: binding.generation
                )
            }
            do {
                let link = try dispatch.currentLink(node: node, authority: authority)
                for offset in stride(from: 0, to: targets.count, by: 256) {
                    let end = min(offset + 256, targets.count)
                    let facts = try await link.session.collectReadiness(.init(
                        targetNodeUUID: node, operationUUID: entry.operationUUID, binding: binding,
                        targets: Array(targets[offset..<end])
                    ), timeout: .seconds(5))
                    guard try dispatch.currentLink(node: node, authority: authority).id == link.id else { break }
                    observations.append(contentsOf: zip(local[offset..<end], facts).map { ($0, $1, link.id) })
                }
            } catch {
                try Task.checkCancellation()
            }
        }
        let now = Int64(Date().timeIntervalSince1970 * 1_000)
        return Set(observations.compactMap { replica, fact, linkID in
            guard fact.state == .ready,
                  fact.observedAtMilliseconds <= now + ClusterDependencyFactRepository.maximumClockLeadMilliseconds,
                  fact.observedAtMilliseconds >= now - ClusterDependencyFactRepository.maximumReadyAgeMilliseconds,
                  (try? dispatch.currentLink(node: replica.nodeUUID, authority: authority).id) == linkID else { return nil }
            return replica
        })
    }

    private func render(_ report: Report, output: CLIOutputFormat) throws -> CLIRunResult {
        let text: String
        if output == .json {
            text = try String(decoding: ControlPlaneCanonicalJSON.encode(report), as: UTF8.self) + "\n"
        } else {
            var lines = report.admitted.map { "Budget permits draining \($0.serviceName)[\($0.replicaIndex)]." }
            lines += report.held.map {
                "Held \($0.replica.serviceName)[\($0.replica.replicaIndex)] because \($0.availableAfterDisruption) surviving replicas are ready and \($0.minimumAvailable) are required."
            }
            lines += report.statefulServices.map { "Held \($0) because it uses storage, credentials, or host access tied to its node." }
            text = lines.joined(separator: "\n") + "\n"
        }
        return CLIRunResult(standardOutput: text, exitCode: report.blocked ? 1 : 0)
    }
}
