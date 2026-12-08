import CryptoKit
import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightControlPlane
import HostwrightCore
import HostwrightManifest
import HostwrightReconciler
import HostwrightScheduler
import HostwrightState

struct DaemonClusterDrainAdmission: Sendable {
    private struct DrainCommitment: Encodable {
        let clusterUUID: UUID
        let membershipEpoch: Int64
        let authorityGeneration: Int64
        let authoritySHA256: String
        let projectUUID: UUID
        let priorOperationUUID: UUID
        let priorPlanSHA256: String
        let sourceNodeUUID: UUID
        let sourceStop: DaemonClusterDrainSourcePlan
        let sourceBinding: ClusterAssignmentBinding
        let sourceServerSHA256: String
        let destinationBindings: [ClusterInitialUpJournal.DrainReservation.Destination]
        let retainedPeers: [ClusterInitialUpJournal.DrainReservation.RetainedPeer]?
        let delegatedImageTrust: [String: ClusterDelegatedImageTrustBundle]?
        let destinationPlans: [DaemonClusterDrainDestinationPlan]
        let placementMapSHA256: String

        func sha256() throws -> String {
            SHA256.hash(data: try ControlPlaneCanonicalJSON.encode(self)).map { String(format: "%02x", $0) }.joined()
        }
    }

    private struct Approval {
        let reservation: ClusterInitialUpJournal.DrainReservation
        let previous: ClusterInitialUpJournal.Entry
        let inputs: ClusterAssignmentRecoveryInputs
        let delegatedImageTrust: [String: ClusterDelegatedImageTrustBundle]?
        let authority: ClusterWorkerRemovalAuthority
    }

    private struct DestinationPin: Equatable {
        let nodeUUID: UUID
        let placement: ClusterNodeRepository.PlacementPin
        let metadata: ClusterPlacementMap.NodeMetadata
    }

    private struct DestinationSelection: Equatable {
        let moves: [DaemonClusterDrainDestinationPlanner.Move]
        let held: [DaemonClusterDrainDestinationPlanner.Held]
        let pins: [DestinationPin]
    }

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
        let destinations: [DaemonClusterDrainDestinationPlanner.Move]
        let heldForDestination: [DaemonClusterDrainDestinationPlanner.Held]
        let unplannedNodes: [UUID]?
        let sourceStop: DaemonClusterDrainSourcePlan?
        let destinationPlans: [DaemonClusterDrainDestinationPlan]
        let drainPlanSHA256: String?

        var blocked: Bool { drainPlanSHA256 == nil }

        init(
            node: UUID, entry: ClusterInitialUpJournal.Entry, wave: ClusterDisruptionWave? = nil, stateful: [String] = [],
            destinations: [DaemonClusterDrainDestinationPlanner.Move] = [], heldForDestination: [DaemonClusterDrainDestinationPlanner.Held] = [],
            sourceStop: DaemonClusterDrainSourcePlan? = nil, destinationPlans: [DaemonClusterDrainDestinationPlan] = [],
            drainPlanSHA256: String? = nil, unplannedNodes: [UUID]? = nil
        ) {
            nodeUUID = node
            projectUUID = entry.projectUUID
            operationUUID = entry.operationUUID
            admitted = wave?.admitted ?? []
            held = wave?.held.map {
                HeldReplica(replica: $0.replica, availableAfterDisruption: $0.availableAfterDisruption, minimumAvailable: $0.minimumAvailable)
            } ?? []
            statefulServices = stateful
            self.destinations = destinations
            self.heldForDestination = heldForDestination
            self.unplannedNodes = unplannedNodes
            self.sourceStop = sourceStop
            self.destinationPlans = destinationPlans
            self.drainPlanSHA256 = drainPlanSHA256
        }
    }

    private struct ReadinessObservation {
        let replica: ClusterReplicaPlacement
        let fact: ClusterDependencyFact
        let linkID: UUID
    }

    private let store: SQLiteStateStore
    private let schedulerNodes: ClusterLifecycleSchedulerNodes
    private let roster: ClusterNodeRepository
    private let reservations: SchedulerAdmissionRepository
    private let journal: ClusterInitialUpJournal
    private let execution: DaemonClusterDrainExecution
    private let dispatch: DaemonClusterWorkerLifecycleDispatch

    init(store: SQLiteStateStore, links: DaemonClusterControlLinks, auditRecorder: (any ControlSecurityAuditRecording)? = nil) {
        self.store = store
        reservations = store.schedulerAdmissions
        schedulerNodes = ClusterLifecycleSchedulerNodes(store: store)
        roster = ClusterNodeRepository(store: store)
        journal = ClusterInitialUpJournal(store: store)
        let dispatch = DaemonClusterWorkerLifecycleDispatch(
            repository: ClusterWorkerRemovalRepository(store: store), links: links, auditRecorder: auditRecorder
        )
        self.dispatch = dispatch
        execution = DaemonClusterDrainExecution(store: store, dispatch: dispatch)
    }

    func preview(project: UUID, node: UUID, output: CLIOutputFormat, subject: String? = nil) async throws -> CLIRunResult {
        let (report, _) = try await plan(project: project, node: node, subject: subject)
        return try render(report, output: output)
    }

    func confirm(
        project: UUID, node: UUID, digest: String, output: CLIOutputFormat,
        operatorFence: DaemonClusterInitialUpAuthorization.OperatorFence
    ) async throws -> CLIRunResult {
        let authorize = operatorFence.validate
        let operatorIdentity = ClusterInitialUpJournal.DrainOperator(subject: operatorFence.subject, generation: operatorFence.generation)
        return try await StateUpgradeService(store: store).withSerializedLifecycleMutation {
            try authorize()
            guard let authority = try self.dispatch.repository.controlAuthority() else { throw ClusterAssignmentStateError.invalidAuthority }
            let work: ClusterInitialUpJournal.SavedDrain
            if let saved = try self.journal.loadDrain(project: project, confirmation: digest, authority: authority) {
                guard saved.reservation.source == node else { throw ClusterPlanCommitmentError.confirmationMismatch }
                work = saved
            } else {
                let (_, planned) = try await self.plan(project: project, node: node, subject: operatorFence.subject, authorize: authorize)
                guard let planned, planned.reservation.confirmation == digest, planned.authority == authority else {
                    throw HostwrightDiagnostic(code: .daemonConflict,
                        message: "This confirmation requires a fresh preview covering every departing replica and every remaining worker.")
                }
                try authorize()
                work = try self.journal.reserveDrain(
                    planned.reservation, inputs: planned.inputs, previous: planned.previous, delegatedImageTrust: planned.delegatedImageTrust,
                    authority: authority, operatorIdentity: operatorIdentity
                )
            }
            return try await self.execution.resume(work, authority: authority, output: output, operatorIdentity: operatorIdentity, authorize: authorize)
        }
    }

    private func plan(
        project: UUID, node: UUID, subject: String?, authorize: @escaping @Sendable () throws -> Void = {}
    ) async throws -> (Report, Approval?) {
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
            return (Report(node: node, entry: entry, stateful: services), nil)
        }
        guard let source = try? liveLink(node, authority: authority) else {
            throw HostwrightDiagnostic(code: .daemonUnavailable, message: "Drain preview requires the source worker's current enrolled link.")
        }
        let wave: ClusterDisruptionWave
        let readiness: [ReadinessObservation]
        let available: Set<ClusterReplicaPlacement>
        if withoutReadiness.held.isEmpty {
            readiness = []
            available = []
            wave = withoutReadiness
        } else {
            let servicesThatNeedReadiness = Set(withoutReadiness.held.map(\.replica.serviceName))
            let surviving = placement.replicas.filter { servicesThatNeedReadiness.contains($0.serviceName) }
            readiness = try await observeReadiness(surviving, entry: entry, authority: authority)
            available = readyReplicas(readiness, authority: authority)
            wave = try planner.nextWave(
                orderedCandidates: candidates, freshAvailable: available, disruptionsInFlight: [], promotedReplacements: []
            )
        }
        let destinations = try planDestinations(for: wave, project: placement, source: node, entry: entry, manifest: manifest, authority: authority)
        let moved = Set(destinations.moves.map(\.source))
        let plannedNodes = Set(destinations.moves.map(\.destination.nodeUUID))
        let retainedNodes = Set(placement.replicas.filter { !moved.contains($0) }.map(\.nodeUUID)).subtracting(plannedNodes).subtracting([node])
        let unplanned = retainedNodes.filter { (try? liveLink($0, authority: authority)) == nil }
        guard !moved.isEmpty, unplanned.isEmpty else {
            let nodes = moved.isEmpty || unplanned.isEmpty ? nil : unplanned.sorted { $0.uuidString < $1.uuidString }
            return (Report(node: node, entry: entry, wave: wave, destinations: destinations.moves,
                           heldForDestination: destinations.held, unplannedNodes: nodes), nil)
        }
        let planRemote: (ClusterWorkerPlanSliceRequest, DaemonClusterControlLinks.Link) async throws -> String = { request, link in
            try await dispatch.planRemoteSlice(request, on: link, authority: authority, subject: subject, timeout: .seconds(5),
                                               authorize: authorize)
        }
        let preparedSource: DaemonClusterDrainSourcePlan.Prepared?
        do {
            preparedSource = try await DaemonClusterDrainSourcePlan.preview(
                moves: destinations.moves, placement: placement, destinationMetadata: destinations.pins.map(\.metadata),
                manifest: manifest, entry: entry, source: source, planRemote: planRemote
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw HostwrightDiagnostic(code: .daemonConflict, message: "The source worker could not verify the exact fenced drain stop plan.")
        }
        let preparedDestinations: [DaemonClusterDrainDestinationPlan.Prepared]
        if let preparedSource {
            do {
                preparedDestinations = try await DaemonClusterDrainDestinationPlan.preview(
                    moves: destinations.moves, source: preparedSource, entry: entry, manifest: manifest, authority: authority, store: store,
                    link: { try liveLink($0, authority: authority) }, planRemote: planRemote
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch let refusal as ClusterWorkerPlanRefusal {
                throw HostwrightDiagnostic(
                    code: .daemonConflict, message: "The destination worker refused the drain plan (\(refusal.reason.rawValue))."
                )
            } catch {
                throw HostwrightDiagnostic(code: .daemonConflict, message: "A destination worker could not verify its drain plan.")
            }
            let refreshed = try planDestinations(for: wave, project: placement, source: node, entry: entry, manifest: manifest, authority: authority)
            guard refreshed == destinations else {
                throw HostwrightDiagnostic(code: .daemonConflict, message: "Destination worker admission changed while verifying the drain plans.")
            }
        } else {
            preparedDestinations = []
        }
        try requireCurrent(entry, node: node, authority: authority)
        guard try liveLink(node, authority: authority).id == source.id else {
            throw HostwrightDiagnostic(code: .daemonConflict, message: "The source worker reconnected during drain preview.")
        }
        guard available == readyReplicas(readiness, authority: authority) else {
            throw HostwrightDiagnostic(code: .daemonConflict, message: "Survivor readiness changed during drain preview.")
        }
        let destinationPlans = preparedDestinations.map(\.plan)
        let peers: [ClusterInitialUpJournal.DrainReservation.RetainedPeer]
        if let preparedSource, let operation = destinationPlans.first?.operationUUID {
            peers = try await DaemonClusterDrainDestinationPlan.previewRetainedPeers(retainedNodes, operation: operation,
                inputs: preparedSource.inputs, entry: entry, link: { try liveLink($0, authority: authority) }, planRemote: planRemote)
            try requireCurrent(entry, node: node, authority: authority)
            guard try liveLink(node, authority: authority).id == source.id,
                  available == readyReplicas(readiness, authority: authority) else {
                throw HostwrightDiagnostic(code: .daemonConflict, message: "Worker readiness changed while verifying retained assignments.")
            }
        } else {
            peers = []
        }
        let pins = Dictionary(uniqueKeysWithValues: destinations.pins.map { ($0.nodeUUID, $0.placement) })
        let confirmedDestinations: [ClusterInitialUpJournal.DrainReservation.Destination] = try preparedDestinations.map {
            guard let pin = pins[$0.plan.nodeUUID] else { throw ClusterAssignmentStateError.invalidBinding }
            return .init(node: $0.plan.nodeUUID, binding: $0.binding, serverSHA256: $0.serverSHA256, pin: pin)
        }
        let bundles = Dictionary(uniqueKeysWithValues: preparedDestinations.compactMap { prepared in
            prepared.imageTrust.map { (prepared.plan.nodeUUID.uuidString.lowercased(), $0) }
        })
        let delegatedImageTrust = bundles.isEmpty ? nil : bundles
        let sourceLeaf = source.session.worker.certificateSHA256
        let digest = try preparedSource.map { prepared in
            try DrainCommitment(
                clusterUUID: authority.clusterUUID, membershipEpoch: authority.membershipEpoch,
                authorityGeneration: authority.authorityGeneration, authoritySHA256: authority.authoritySHA256,
                projectUUID: project, priorOperationUUID: entry.operationUUID, priorPlanSHA256: entry.planSHA256,
                sourceNodeUUID: node, sourceStop: prepared.plan, sourceBinding: prepared.binding, sourceServerSHA256: sourceLeaf,
                destinationBindings: confirmedDestinations, retainedPeers: peers.isEmpty ? nil : peers,
                delegatedImageTrust: delegatedImageTrust, destinationPlans: destinationPlans,
                placementMapSHA256: prepared.inputs.placementMapSHA256
            ).sha256()
        }
        let report = Report(
            node: node, entry: entry, wave: wave, destinations: destinations.moves, heldForDestination: destinations.held,
            sourceStop: preparedSource?.plan, destinationPlans: destinationPlans, drainPlanSHA256: digest
        )
        guard let preparedSource, let digest, let destinationOperation = destinationPlans.first?.operationUUID,
              destinationPlans.allSatisfy({ $0.operationUUID == destinationOperation }) else { return (report, nil) }
        let graph = try ClusterReplicaActionGraph(manifest: manifest, placements: preparedSource.placement, controlNodeUUID: authority.controlNodeUUID)
        var references = try destinationPlans.map {
            try ClusterNodePlanReference(nodeUUID: $0.nodeUUID, assignmentGeneration: $0.assignmentGeneration, nodePlanSHA256: $0.nodePlanSHA256)
        }
        references += try peers.map { peer in
            try ClusterNodePlanReference(nodeUUID: peer.node, assignmentGeneration: peer.binding.generation, nodePlanSHA256: peer.binding.nodePlanSHA256)
        }
        if preparedSource.placement.replicas.contains(where: { $0.nodeUUID == node }) {
            references.append(try ClusterNodePlanReference(nodeUUID: node, assignmentGeneration: preparedSource.binding.generation,
                                                          nodePlanSHA256: preparedSource.binding.nodePlanSHA256))
        }
        let standard = try ClusterPlanCommitment(
            nodePlans: references,
            crossNodeDependencyEdges: Array(graph.dependencies.filter { $0.dependent.nodeUUID != $0.prerequisite.nodeUUID })
        )
        let reservation = ClusterInitialUpJournal.DrainReservation(
            confirmation: digest, destinationPlanSHA256: standard.clusterPlanSHA256, previousOperation: entry.operationUUID,
            source: node, sourceOperation: preparedSource.plan.operationUUID, sourceBinding: preparedSource.binding,
            sourceServerSHA256: sourceLeaf, destinationOperation: destinationOperation, destinations: confirmedDestinations, peers: peers
        )
        return (report, Approval(reservation: reservation, previous: entry, inputs: preparedSource.inputs,
                                 delegatedImageTrust: delegatedImageTrust, authority: authority))
    }

    private func planDestinations(
        for wave: ClusterDisruptionWave, project: ClusterPlacementMap, source: UUID, entry: ClusterInitialUpJournal.Entry,
        manifest: HostwrightManifest, authority: ClusterWorkerRemovalAuthority
    ) throws -> DestinationSelection {
        guard !wave.admitted.isEmpty else { return DestinationSelection(moves: [], held: [], pins: []) }
        guard let identity = try roster.localControlIdentity(), identity.nodeUUID == authority.controlNodeUUID else {
            throw ClusterAssignmentStateError.invalidAuthority
        }
        let snapshot = try schedulerNodes.snapshot(
            input: SchedulerEngineInput(pendingWorkloads: [], nodes: []), identity: identity,
            provider: "unreported", runtime: "unreported", now: Date(), refreshControl: false
        )
        let live = Dictionary(uniqueKeysWithValues: snapshot.input.nodes.compactMap { node -> (UUID, UUID)? in
            guard node.nodeID != source, node.nodeID != authority.controlNodeUUID,
                  let link = try? liveLink(node.nodeID, authority: authority) else { return nil }
            return (node.nodeID, link.id)
        })
        let candidateNodes = Set(live.keys)
        let occupancy = try journal.placementUsage(on: candidateNodes, excluding: project.projectUUID, authority: authority)
        let active = try reservations.activeReservations().filter { candidateNodes.contains($0.nodeID) }
        let chosen = try DaemonClusterDrainDestinationPlanner.plan(
            manifest: manifest, entry: entry, placement: project, admitted: wave.admitted,
            nodes: snapshot.input.nodes.filter { candidateNodes.contains($0.nodeID) },
            otherProjects: occupancy, reservations: active, runReservations: snapshot.runReservations
        )
        if !chosen.moves.isEmpty {
            guard try journal.placementUsage(on: candidateNodes, excluding: project.projectUUID, authority: authority) == occupancy,
                  try reservations.activeReservations().filter({ candidateNodes.contains($0.nodeID) }) == active,
                  try candidateNodes.allSatisfy({
                      try ClusterControlRunJournal(store: store).allocation(node: $0).runs == snapshot.runReservations[$0, default: .zero]
                  }) else {
                throw HostwrightDiagnostic(code: .daemonConflict, message: "Destination worker capacity changed during drain preview.")
            }
        }
        let destinations = Set(chosen.moves.map(\.destination.nodeUUID)).sorted { $0.uuidString < $1.uuidString }
        let pins = try destinations.map { node in
            guard try liveLink(node, authority: authority).id == live[node],
                  let latest = try roster.load(nameOrUUID: node.uuidString),
                  let capacity = snapshot.reports[node], let metadata = snapshot.metadataDigests[node],
                  ClusterLifecycleSchedulerNodes.exclusionReason(latest) == nil, latest.capacity == capacity,
                  try latest.placementMetadataDigest() == metadata else {
                throw HostwrightDiagnostic(code: .daemonConflict, message: "Destination worker admission changed during drain preview.")
            }
            return DestinationPin(nodeUUID: node, placement: .init(name: latest.name, metadataDigest: metadata, report: capacity),
                metadata: .init(nodeUUID: node, labels: latest.schedulerLabels, taints: latest.taints ?? []))
        }
        return DestinationSelection(moves: chosen.moves, held: chosen.held, pins: pins)
    }

    private func liveLink(_ node: UUID, authority: ClusterWorkerRemovalAuthority) throws -> DaemonClusterControlLinks.Link {
        let link = try dispatch.currentLink(node: node, authority: authority)
        try link.session.requireUnfenced()
        return link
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

    private func observeReadiness(
        _ replicas: [ClusterReplicaPlacement], entry: ClusterInitialUpJournal.Entry, authority: ClusterWorkerRemovalAuthority
    ) async throws -> [ReadinessObservation] {
        var observations: [ReadinessObservation] = []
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
                let link = try liveLink(node, authority: authority)
                for offset in stride(from: 0, to: targets.count, by: 256) {
                    let end = min(offset + 256, targets.count)
                    let facts = try await dispatch.collectReadiness(.init(
                        targetNodeUUID: node, operationUUID: entry.operationUUID, binding: binding,
                        targets: Array(targets[offset..<end])
                    ), on: link, timeout: .seconds(5))
                    guard try liveLink(node, authority: authority).id == link.id else { break }
                    observations.append(contentsOf: zip(local[offset..<end], facts).map {
                        ReadinessObservation(replica: $0, fact: $1, linkID: link.id)
                    })
                }
            } catch {
                try Task.checkCancellation()
            }
        }
        return observations
    }

    private func readyReplicas(
        _ observations: [ReadinessObservation], authority: ClusterWorkerRemovalAuthority
    ) -> Set<ClusterReplicaPlacement> {
        let now = Int64(Date().timeIntervalSince1970 * 1_000)
        return Set(observations.compactMap { observation in
            let fact = observation.fact
            let replica = observation.replica
            guard fact.state == .ready,
                  fact.observedAtMilliseconds <= now + ClusterDependencyFactRepository.maximumClockLeadMilliseconds,
                  fact.observedAtMilliseconds >= now - ClusterDependencyFactRepository.maximumReadyAgeMilliseconds,
                  (try? liveLink(replica.nodeUUID, authority: authority).id) == observation.linkID else { return nil }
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
            lines += report.destinations.map {
                "Proposed destination for \($0.source.serviceName)[\($0.source.replicaIndex)] is \($0.destination.nodeUUID.uuidString.lowercased())."
            }
            lines += report.heldForDestination.map {
                "Held \($0.replica.serviceName)[\($0.replica.replicaIndex)] because no current enrolled worker can admit it."
            }
            lines += report.statefulServices.map { "Held \($0) because it uses storage, credentials, or host access tied to its node." }
            if let unplanned = report.unplannedNodes {
                let nodes = unplanned.map { $0.uuidString.lowercased() }.joined(separator: ", ")
                lines.append("Held because this move has no verified assignment plan for remaining nodes \(nodes).")
            }
            if let sourceStop = report.sourceStop {
                lines.append("Source worker verified stop plan \(sourceStop.nodePlanSHA256).")
            }
            lines += report.destinationPlans.map {
                "Destination worker \($0.nodeUUID.uuidString.lowercased()) verified plan \($0.nodePlanSHA256)."
            }
            if let digest = report.drainPlanSHA256 {
                lines.append("Drain plan digest \(digest).")
            }
            text = lines.joined(separator: "\n") + "\n"
        }
        return CLIRunResult(standardOutput: text, exitCode: report.blocked ? 1 : 0)
    }
}
