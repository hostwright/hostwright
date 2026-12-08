import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightControlPlane
import HostwrightCore
import HostwrightManifest
import HostwrightReconciler
import HostwrightRuntime
import HostwrightState

struct DaemonClusterProjectStatus: Sendable {
    private struct Page: Encodable {
        let kind = "status.cluster.project"
        let projectUUID: UUID
        let projectName: String
        let operationUUID: UUID
        let operationKind: String
        let replicas: [Replica]
        let nextReplicaOffset: Int?
    }

    private struct Replica: Encodable {
        let service: String
        let index: Int
        let nodeUUID: UUID
        let placementID: UUID
        let assignmentGeneration: Int64
        let assignmentOutcome: ClusterInitialUpJournal.Outcome.Status
        let observationStatus: String
        let observation: ClusterReplicaObservation.Native?

        private enum CodingKeys: String, CodingKey {
            case service, index, nodeUUID, placementID, assignmentGeneration, assignmentOutcome, observationStatus, observation
        }

        func encode(to encoder: Encoder) throws {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(service, forKey: .service)
            try fields.encode(index, forKey: .index)
            try fields.encode(nodeUUID, forKey: .nodeUUID)
            try fields.encode(placementID, forKey: .placementID)
            try fields.encode(assignmentGeneration, forKey: .assignmentGeneration)
            try fields.encode(assignmentOutcome, forKey: .assignmentOutcome)
            try fields.encode(observationStatus, forKey: .observationStatus)
            try fields.encode(observation, forKey: .observation)
        }
    }

    private let journal: ClusterInitialUpJournal
    private let dispatch: DaemonClusterWorkerLifecycleDispatch
    private let cache: ClusterReplicaStatusRepository
    private let auditRecorder: (any ControlSecurityAuditRecording)?
    private let controlReadiness: ClusterAssignedReadinessCollection?

    init(store: SQLiteStateStore, links: DaemonClusterControlLinks, auditRecorder: (any ControlSecurityAuditRecording)? = nil,
         controlRuntime: (@Sendable (RuntimeProviderID) throws -> any RuntimeAdapter)? = nil) {
        self.auditRecorder = auditRecorder
        let probes = ClusterAssignedLiveReadiness(store: store)
        controlReadiness = controlRuntime.map { ClusterAssignedReadinessCollection(store: store, runtime: $0,
            probe: { try await probes.sample($0) }) }
        journal = ClusterInitialUpJournal(store: store)
        cache = ClusterReplicaStatusRepository(store: store)
        dispatch = DaemonClusterWorkerLifecycleDispatch(repository: ClusterWorkerRemovalRepository(store: store), links: links)
    }

    func run(_ options: ClusterProjectStatusOptions, subject: String? = nil, authorize: @escaping @Sendable () throws -> Void) async throws -> CLIRunResult {
        try authorize()
        let project = options.project
        guard let authority = try dispatch.repository.controlAuthority(),
              let status = try journal.projectStatus(project: project, authority: authority) else {
            throw HostwrightDiagnostic(code: .daemonUnavailable, message: "No current cluster assignment matched that project.")
        }
        let placement = try ClusterSupersededStopPlan.placementMap(status.inputs, project: project)
        let manifest = try ManifestValidator.validated(status.inputs.canonicalManifest)
        guard let name = manifest.project else { throw ClusterAssignmentStateError.invalidBinding }
        guard options.fromReplica <= placement.replicas.count else {
            throw HostwrightDiagnostic(code: .commandUsage, message: "Replica offset exceeds the current placement count.")
        }
        let end = min(options.fromReplica + 4, placement.replicas.count)
        let selected = placement.replicas[options.fromReplica..<end]
        var targets: [ClusterReplicaPlacement: ClusterDependencyTarget] = [:]
        for replica in selected {
            guard let node = status.nodes[replica.nodeUUID],
                  let placementID = UUID(uuidString: replica.placementID(projectUUID: project)) else {
                throw ClusterAssignmentStateError.invalidBinding
            }
            targets[replica] = try ClusterDependencyTarget(projectUUID: project, nodeUUID: replica.nodeUUID, placementID: placementID,
                placementEpoch: replica.epoch, assignmentGeneration: node.binding.generation)
        }

        var samples: [ClusterDependencyTarget: (value: ClusterReplicaObservation.Native, fresh: Bool)] = [:]
        var observedLinks: [DaemonClusterControlLinks.Link] = []
        let groups = Dictionary(grouping: selected, by: \.nodeUUID)
        for node in groups.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            try Task.checkCancellation()
            try authorize()
            guard let binding = status.nodes[node], binding.outcome == .executed else { continue }
            let requested = groups[node, default: []].compactMap { targets[$0] }
            if node == authority.controlNodeUUID {
                if let controlReadiness {
                    do {
                        let observations = try await controlReadiness.observeControlReplicas(requested, expected: status,
                            authority: authority, authorize: authorize)
                        for observation in observations {
                            if let value = observation.observation { samples[observation.target] = (value, true) }
                        }
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        try authorize()
                    }
                }
                continue
            }
            let collected = try await observe(requested, node: node, binding: binding, status: status,
                                              authority: authority, subject: subject, authorize: authorize)
            if let collected {
                observedLinks.append(collected.link)
                for observation in collected.samples {
                    if let value = observation.observation { samples[observation.target] = (value, true) }
                }
            } else {
                try authorize()
                for observation in try cache.lastKnown(requested, node: node, expected: status, authority: authority) {
                    if let value = observation.observation { samples[observation.target] = (value, false) }
                }
            }
        }
        guard try journal.projectStatus(project: project, authority: authority) == status, dispatch.links.areCurrent(observedLinks) else {
            throw HostwrightDiagnostic(code: .daemonConflict, message: "Cluster assignments or enrolled links changed while gathering status. Retry the request.")
        }
        try authorize()
        let replicas = try selected.map { replica in
            guard let target = targets[replica], let node = status.nodes[replica.nodeUUID] else {
                throw ClusterAssignmentStateError.invalidBinding
            }
            let native = samples[target]
            return Replica(service: replica.serviceName, index: replica.replicaIndex, nodeUUID: replica.nodeUUID,
                placementID: target.placementID, assignmentGeneration: node.binding.generation, assignmentOutcome: node.outcome,
                observationStatus: native.map { $0.fresh ? "observed" : "last-known" } ?? "unavailable", observation: native?.value)
        }
        let page = Page(projectUUID: project, projectName: name, operationUUID: status.operation, operationKind: status.operationKind, replicas: replicas,
                        nextReplicaOffset: end < placement.replicas.count ? end : nil)
        if options.output == .json {
            return CLIRunResult(standardOutput: String(decoding: try ControlPlaneCanonicalJSON.encode(page), as: UTF8.self) + "\n")
        }
        let observedAt = ISO8601DateFormatter()
        observedAt.formatOptions.insert(.withFractionalSeconds)
        let rows = replicas.map { replica in
            let identity = "\(replica.service)[\(replica.index)] \(replica.nodeUUID.uuidString.lowercased()) generation \(replica.assignmentGeneration)"
            guard let observation = replica.observation else {
                return "\(identity) unavailable (assignment \(replica.assignmentOutcome.rawValue))"
            }
            let row = "\(identity) \(observation.lifecycle.rawValue)"
            guard replica.observationStatus == "last-known" else { return row }
            let lastSeen = Date(timeIntervalSince1970: TimeInterval(observation.observedAtMilliseconds) / 1_000)
            return "\(row) (last known at \(observedAt.string(from: lastSeen)))"
        }
        let tail = page.nextReplicaOffset.map { ["Next replica offset \($0)"] } ?? []
        let operation = "Cluster \(page.operationKind) operation \(page.operationUUID.uuidString.lowercased())"
        return CLIRunResult(standardOutput: ([name, operation] + rows + tail).joined(separator: "\n") + "\n")
    }

    private func observe(
        _ targets: [ClusterDependencyTarget], node: UUID, binding: ClusterInitialUpJournal.ProjectStatus.Node,
        status: ClusterInitialUpJournal.ProjectStatus, authority: ClusterWorkerRemovalAuthority,
        subject: String?, authorize: @escaping @Sendable () throws -> Void
    ) async throws -> (link: DaemonClusterControlLinks.Link, samples: [ClusterReplicaObservation])? {
        guard let link = try? dispatch.currentLink(node: node, authority: authority) else { return nil }
        let observations: [ClusterReplicaObservation]
        do {
            observations = try await link.session.observeReplicas(
                .init(targetNodeUUID: node, operationUUID: binding.operation, binding: binding.binding, targets: targets),
                timeout: .seconds(5), recorder: auditRecorder, subject: subject
            ) {
                try authorize()
                guard dispatch.links.areCurrent([link]) else { throw ClusterEnrolledLinkError.unauthorizedPeer }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
        try authorize()
        var accepted: [ClusterReplicaObservation] = []
        let recorded = try dispatch.links.recordIfCurrent(link, requiring: [link]) {
            try authorize()
            accepted = try cache.record(observations, node: node, serverSHA256: link.target.serverSHA256,
                                        expected: status, authority: authority)
        }
        return recorded ? (link, accepted) : nil
    }

}
