import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightControlPlane
import HostwrightCore
import HostwrightManifest
import HostwrightReconciler
import HostwrightState

struct DaemonClusterDrainExecution: Sendable {
    private struct Result: Encodable {
        let kind = "node.drain"
        let nodeUUID: UUID
        let projectUUID: UUID
        let drainPlanSHA256: String
        let sourceStopped: Bool
        let destinationsStarted: [UUID]
        let remainingSourceReplicas: Int?
    }

    private struct SurvivingReadiness {
        let links: [DaemonClusterControlLinks.Link]
        let expiresAtMilliseconds: Int64
    }

    private let journal: ClusterInitialUpJournal
    private let dispatch: DaemonClusterWorkerLifecycleDispatch
    private let roster: ClusterNodeRepository
    private let store: SQLiteStateStore
    private let controlEnvironment: (@Sendable (String) -> CLIEnvironment)?

    init(store: SQLiteStateStore, dispatch: DaemonClusterWorkerLifecycleDispatch, controlEnvironment: (@Sendable (String) -> CLIEnvironment)? = nil) {
        self.store = store
        self.controlEnvironment = controlEnvironment
        journal = ClusterInitialUpJournal(store: store)
        self.dispatch = dispatch
        roster = ClusterNodeRepository(store: store)
    }

    func resume(
        _ saved: ClusterInitialUpJournal.SavedDrain, authority: ClusterWorkerRemovalAuthority, output: CLIOutputFormat,
        operatorIdentity: ClusterInitialUpJournal.DrainOperator,
        authorize: @escaping @Sendable () throws -> Void
    ) async throws -> CLIRunResult {
        let reservation = saved.reservation
        let project = reservation.sourceBinding.projectUUID
        let manifest = try ManifestValidator.validated(saved.inputs.canonicalManifest)
        let replacement = try JSONDecoder().decode(ClusterPlacementMap.self, from: Data(saved.inputs.canonicalPlacementMapJSON.utf8))
        if saved.destinationsStarted.count == reservation.destinations.count {
            return try render(saved, project: project, output: output)
        }
        guard let previous = try journal.load(project: project), previous.operationUUID == reservation.previousOperation,
              previous.options.matches(authority), try !journal.hasTeardown(project: project) else {
            throw ClusterAssignmentStateError.staleAssignment
        }

        try saved.requireDestinationTrust(authority: authority)
        var bindings = Dictionary(uniqueKeysWithValues: reservation.destinations.map { ($0.node, $0.binding) })
        var retained = Set(reservation.peers.map(\.node))
        for peer in reservation.peers { bindings[peer.node] = peer.binding }
        if reservation.retainsSource { retained.insert(reservation.source) }
        if reservation.retainsSource { bindings[reservation.source] = reservation.sourceBinding }
        // Validate the destination plan before stopping anything on the source.
        let preview = try dispatch.restore(
            offers: bindings.mapValues { try offer($0, saved.inputs) }, operationUUID: reservation.destinationOperation,
            timeoutSeconds: previous.options.timeoutSeconds, parallelism: previous.options.parallelism, nodePlans: bindings.map {
                try ClusterNodePlanReference(nodeUUID: $0.key, assignmentGeneration: $0.value.generation,
                                             nodePlanSHA256: $0.value.nodePlanSHA256)
            },
            expectedClusterSHA256: reservation.destinationPlanSHA256, authority: authority, delegatedImageTrust: saved.delegatedImageTrust,
            externallyVerified: retained, includesControl: reservation.controlManifestPath != nil
        )
        let requireCurrent: @Sendable () throws -> Void = {
            try Task.checkCancellation()
            try authorize()
            guard let current = try journal.loadDrain(project: project, confirmation: saved.confirmation, authority: authority),
                  current.reservation == reservation, current.inputs == saved.inputs,
                  current.delegatedImageTrust == saved.delegatedImageTrust else {
                throw ClusterAssignmentStateError.staleAssignment
            }
        }
        let control: DaemonClusterWorkerLifecycleDispatch.ControlCallbacks?
        if let path = reservation.controlManifestPath {
            guard let controlEnvironment else { throw ClusterAssignmentStateError.invalidAuthority }
            let environment = controlEnvironment(previous.options.subject)
            let local = ClusterWorkerLifecyclePlanning(environment: environment)
            let readiness = ClusterAssignedLiveReadiness(store: store)
            let collector = ClusterAssignedReadinessCollection(store: store, runtime: environment.runtimeAdapterForProvider,
                allowRecordingInventory: environment.clusterWorkerResetRuntimeMode.allowsRecordingInventory,
                probe: { try await readiness.sample($0) })
            let requireLocalDestination: @Sendable () throws -> Void = {
                try requireCurrent()
                guard try roster.load(nameOrUUID: authority.controlNodeUUID.uuidString)?.cordoned == false else {
                    throw ClusterAssignmentStateError.staleAssignment
                }
            }
            control = .init(collect: { targets, binding, operation in
                try await collector.collectControlUp(targets, binding: binding, operation: operation, authority: authority,
                    authorize: requireLocalDestination)
            }, execute: { request, binding, evidence in
                let options = LifecycleCLIOptions(command: .up, manifestPath: path, confirmationPlanSHA256: binding.nodePlanSHA256,
                    dryRun: false, timeoutSeconds: request.timeoutSeconds, parallelism: request.parallelism)
                let result = try await local.executeControlUp(options: options, binding: binding, operationUUID: request.operationUUID,
                    assignmentGenerations: request.assignmentGenerations, authority: authority, controlEvidence: evidence,
                    authorize: requireLocalDestination)
                return try DaemonWorkerLifecycleExecution.sliceResult(result, operation: request.operationUUID, store: store)
            })
        } else {
            control = nil
        }
        if !saved.sourceStopped {
            try requireCurrent()
            let readiness = try await verifySurvivingReadiness(
                previous: previous, replacement: replacement, manifest: manifest, reservation: reservation,
                authority: authority, authorize: requireCurrent
            )
            let source = try dispatch.currentLink(node: reservation.source, authority: authority)
            guard source.session.worker.certificateSHA256 == reservation.sourceServerSHA256,
                  let predecessor = previous.assignments[reservation.source] else { throw ClusterAssignmentStateError.staleAssignment }
            let request = try ClusterWorkerPlanSliceRequest(
                targetNodeUUID: reservation.source, operationUUID: reservation.sourceOperation,
                offer: offer(reservation.sourceBinding, saved.inputs), command: .stop,
                timeoutSeconds: previous.options.timeoutSeconds, parallelism: 1,
                assignmentGenerations: [reservation.source: reservation.sourceBinding.generation],
                supersededStop: .init(predecessor: predecessor, previousOperationUUID: previous.operationUUID)
            )
            let requireStop: @Sendable () throws -> Void = {
                try requireCurrent()
                try saved.requireDestinationTrust(authority: authority)
                try requireDestinationsBeforeStop(reservation, authority: authority)
                for peer in reservation.peers { _ = try currentPeerLink(peer, authority: authority) }
                guard Int64(Date().timeIntervalSince1970 * 1_000) <= readiness.expiresAtMilliseconds,
                      dispatch.links.areCurrent(readiness.links + [source]),
                      try roster.load(nameOrUUID: reservation.source.uuidString)?.cordoned == true else {
                    throw ClusterAssignmentStateError.staleAssignment
                }
            }
            try requireStop()
            let startedAt = ContinuousClock.now
            let receipt: ClusterWorkerExecuteSliceResult
            do {
                receipt = try await dispatch.executeRemoteSlice(request, on: source, confirmation: reservation.sourceBinding.nodePlanSHA256,
                    timeout: .seconds(previous.options.timeoutSeconds), subject: operatorIdentity.subject, authorize: requireStop)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try requireCurrent()
                return try render(saved, project: project, output: output)
            }
            guard receipt.status == .succeeded || receipt.status == .alreadySucceeded else {
                return try render(saved, project: project, output: output)
            }
            let recorded = try dispatch.links.recordIfCurrent(source, requiring: readiness.links) {
                try requireCurrent()
                try source.session.requireUnfenced()
                try journal.recordDrainSourceStop(saved, operation: receipt.operationUUID, planSHA256: receipt.nodePlanSHA256,
                    serverSHA256: source.session.worker.certificateSHA256, authority: authority, operatorIdentity: operatorIdentity,
                    latencyMilliseconds: DaemonClusterWorkerLifecycleDispatch.assignmentLatency(since: startedAt))
            }
            guard recorded else { return try render(saved, project: project, output: output) }
        }
        guard let afterSource = try journal.loadDrain(project: project, confirmation: saved.confirmation, authority: authority) else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        for peer in reservation.peers where !afterSource.peersVerified.contains(peer.node) {
            guard let binding = previous.assignments[peer.node] else { throw ClusterAssignmentStateError.invalidBinding }
            let link = try currentPeerLink(peer, authority: authority)
            let request = try ClusterWorkerPlanSliceRequest(
                targetNodeUUID: peer.node, operationUUID: reservation.destinationOperation, offer: offer(peer.binding, saved.inputs), command: .stop,
                timeoutSeconds: previous.options.timeoutSeconds, parallelism: 1, assignmentGenerations: [peer.node: peer.binding.generation],
                supersededStop: .init(predecessor: binding, previousOperationUUID: previous.operationUUID, retainsLocalPlacements: true)
            )
            let startedAt = ContinuousClock.now
            let receipt: ClusterWorkerExecuteSliceResult
            do {
                receipt = try await dispatch.executeRemoteSlice(request, on: link, confirmation: peer.binding.nodePlanSHA256,
                    timeout: .seconds(previous.options.timeoutSeconds), subject: operatorIdentity.subject) {
                    try requireCurrent()
                    guard try currentPeerLink(peer, authority: authority).id == link.id else { throw ClusterAssignmentStateError.staleAssignment }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try requireCurrent()
                return try render(afterSource, project: project, output: output)
            }
            guard receipt.status == .succeeded || receipt.status == .alreadySucceeded else {
                return try render(afterSource, project: project, output: output)
            }
            let recorded = try dispatch.links.recordIfCurrent(link, requiring: [link]) {
                try requireCurrent()
                try journal.recordDrainRetainedPeer(afterSource, node: peer.node, operation: receipt.operationUUID,
                    planSHA256: receipt.nodePlanSHA256, serverSHA256: link.target.serverSHA256, authority: authority, operatorIdentity: operatorIdentity,
                    latencyMilliseconds: DaemonClusterWorkerLifecycleDispatch.assignmentLatency(since: startedAt))
            }
            guard recorded else { return try render(afterSource, project: project, output: output) }
        }
        guard let ready = try journal.loadDrain(project: project, confirmation: saved.confirmation, authority: authority),
              ready.sourceStopped, ready.peersVerified.count == reservation.peers.count else { throw ClusterAssignmentStateError.staleAssignment }
        let requireDestination: @Sendable () throws -> Void = {
            try requireCurrent()
            for destination in reservation.destinations where !ready.destinationsStarted.contains(destination.node) {
                if let leaf = destination.serverSHA256 {
                    try dispatch.repository.requireActiveWorker(destination.node, authority: authority, presentedLeaf: .server(leaf))
                }
                guard try roster.load(nameOrUUID: destination.node.uuidString)?.cordoned == false else {
                    throw ClusterAssignmentStateError.staleAssignment
                }
            }
        }
        _ = try await dispatch.execute(preview, confirmation: reservation.destinationPlanSHA256,
            completed: ready.destinationsStarted.union(retained), subject: operatorIdentity.subject,
            requireAuthorization: requireDestination, control: control, record: { outcome in
            guard let result = outcome.result, result.status == .succeeded || result.status == .alreadySucceeded,
                  let target = reservation.destinations.first(where: { $0.node == outcome.nodeUUID }) else { return }
            try journal.recordDrainDestination(ready, node: target.node, operation: result.operationUUID,
                planSHA256: result.nodePlanSHA256, serverSHA256: target.serverSHA256, authority: authority, operatorIdentity: operatorIdentity,
                latencyMilliseconds: outcome.latencyMilliseconds)
        })
        guard let final = try journal.loadDrain(project: project, confirmation: saved.confirmation, authority: authority) else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        return try render(final, project: project, output: output)
    }

    private func currentPeerLink(_ peer: ClusterInitialUpJournal.DrainReservation.RetainedPeer,
                                 authority: ClusterWorkerRemovalAuthority) throws -> DaemonClusterControlLinks.Link {
        let link = try dispatch.currentLink(node: peer.node, authority: authority)
        guard link.target.serverSHA256 == peer.serverSHA256 else { throw ClusterAssignmentStateError.staleAssignment }
        return link
    }

    private func verifySurvivingReadiness(
        previous: ClusterInitialUpJournal.Entry, replacement: ClusterPlacementMap, manifest: HostwrightManifest,
        reservation: ClusterInitialUpJournal.DrainReservation, authority: ClusterWorkerRemovalAuthority,
        authorize: () throws -> Void
    ) async throws -> SurvivingReadiness {
        let original = try JSONDecoder().decode(ClusterPlacementMap.self, from: Data(previous.inputs.canonicalPlacementMapJSON.utf8))
        let departing = try original.supersededLocalReplicas(
            replacedBy: replacement, manifest: manifest, source: reservation.source, control: authority.controlNodeUUID
        )
        let planner = try ClusterDisruptionPlanner(
            manifest: manifest, placements: original, controlNodeUUID: authority.controlNodeUUID, mode: .drain(nodeUUID: reservation.source)
        )
        let baseline = try planner.nextWave(orderedCandidates: departing, freshAvailable: [], disruptionsInFlight: [], promotedReplacements: [])
        guard !baseline.held.isEmpty else { return SurvivingReadiness(links: [], expiresAtMilliseconds: .max) }
        let services = Set(baseline.held.map(\.replica.serviceName))
        let moving = Set(departing)
        let survivors = original.replicas.filter { !moving.contains($0) && services.contains($0.serviceName) }
        let grouped = Dictionary(grouping: survivors, by: \.nodeUUID)
        var ready = Set<ClusterReplicaPlacement>()
        var deadline = Int64.max
        var links: [DaemonClusterControlLinks.Link] = []
        for (node, replicas) in grouped {
            try authorize()
            guard let binding = previous.assignments[node] else { throw ClusterAssignmentStateError.invalidBinding }
            let link = try dispatch.currentLink(node: node, authority: authority)
            func observe(_ selected: ClusterAssignmentBinding, operation: UUID) async throws -> [(ClusterReplicaPlacement, ClusterDependencyFact)] {
                let targets = try replicas.map { replica in
                    guard let id = UUID(uuidString: replica.placementID(projectUUID: previous.projectUUID)) else {
                        throw ClusterAssignmentStateError.invalidBinding
                    }
                    return try ClusterDependencyTarget(projectUUID: previous.projectUUID, nodeUUID: node, placementID: id,
                        placementEpoch: replica.epoch, assignmentGeneration: selected.generation)
                }
                let byTarget = Dictionary(uniqueKeysWithValues: zip(targets, replicas))
                var observations: [(ClusterReplicaPlacement, ClusterDependencyFact)] = []
                for offset in stride(from: 0, to: targets.count, by: 256) {
                    let facts = try await dispatch.collectReadiness(
                        .init(targetNodeUUID: node, operationUUID: operation, binding: selected,
                              targets: Array(targets[offset..<min(offset + 256, targets.count)])), on: link, timeout: .seconds(5)
                    )
                    observations += facts.compactMap { fact in byTarget[fact.target].map { ($0, fact) } }
                }
                return observations
            }
            let observations: [(ClusterReplicaPlacement, ClusterDependencyFact)]
            do {
                observations = try await observe(binding, operation: previous.operationUUID)
            } catch {
                try Task.checkCancellation()
                guard reservation.retainsSource, node == reservation.source else { throw error }
                try authorize()
                // A verified stop can advance the worker's assignment before its reply reaches control.
                observations = try await observe(reservation.sourceBinding, operation: reservation.sourceOperation)
            }
            let now = Int64(try ClusterEnrolledLinkHandshake.milliseconds())
            for (replica, fact) in observations where fact.state == .ready {
                guard fact.observedAtMilliseconds <= now + ClusterDependencyFactRepository.maximumClockLeadMilliseconds,
                      fact.observedAtMilliseconds >= now - ClusterDependencyFactRepository.maximumReadyAgeMilliseconds else { continue }
                ready.insert(replica)
                deadline = min(deadline, fact.observedAtMilliseconds + ClusterDependencyFactRepository.maximumReadyAgeMilliseconds)
            }
            links.append(link)
        }
        let checked = try planner.nextWave(orderedCandidates: departing, freshAvailable: ready, disruptionsInFlight: [], promotedReplacements: [])
        guard checked.held.isEmpty, dispatch.links.areCurrent(links) else {
            throw HostwrightDiagnostic(code: .daemonConflict, message: "The source stop is held until surviving replicas are ready.")
        }
        return SurvivingReadiness(links: links, expiresAtMilliseconds: deadline)
    }

    private func requireDestinationsBeforeStop(
        _ reservation: ClusterInitialUpJournal.DrainReservation, authority: ClusterWorkerRemovalAuthority
    ) throws {
        for destination in reservation.destinations {
            if let leaf = destination.serverSHA256 {
                guard try dispatch.currentLink(node: destination.node, authority: authority).session.worker.certificateSHA256 == leaf else {
                    throw ClusterAssignmentStateError.staleAssignment
                }
            }
            guard let node = try roster.load(nameOrUUID: destination.node.uuidString), let report = node.capacity,
                  let metadata = try node.placementMetadataDigest(), ClusterLifecycleSchedulerNodes.exclusionReason(node) == nil,
                  destination.pin.permitsDrainReplay(with: .init(name: node.name, metadataDigest: metadata, report: report)) else {
                throw HostwrightDiagnostic(code: .daemonConflict, message: "A saved drain destination is no longer eligible.")
            }
        }
    }

    private func offer(_ binding: ClusterAssignmentBinding, _ inputs: ClusterAssignmentRecoveryInputs) throws -> ClusterAssignmentOffer {
        try ClusterAssignmentOffer(assignmentUUID: binding.assignmentUUID, projectUUID: binding.projectUUID, generation: binding.generation,
                                   fencingToken: binding.fencingToken, inputs: inputs)
    }

    private func render(_ saved: ClusterInitialUpJournal.SavedDrain, project: UUID, output: CLIOutputFormat) throws -> CLIRunResult {
        let complete = saved.sourceStopped && saved.destinationsStarted.count == saved.reservation.destinations.count
        let destinations = saved.destinationsStarted.sorted { $0.uuidString < $1.uuidString }
        let remaining: Int? = if complete {
            try JSONDecoder().decode(ClusterPlacementMap.self, from: Data(saved.inputs.canonicalPlacementMapJSON.utf8))
                .replicas.count { $0.nodeUUID == saved.reservation.source }
        } else {
            nil
        }
        let result = Result(nodeUUID: saved.reservation.source, projectUUID: project, drainPlanSHA256: saved.confirmation,
                            sourceStopped: saved.sourceStopped, destinationsStarted: destinations, remainingSourceReplicas: remaining)
        let text = if output == .json {
            String(decoding: try ControlPlaneCanonicalJSON.encode(result), as: UTF8.self) + "\n"
        } else if let remaining, remaining > 0 {
            "Drain wave completed. \(remaining) replicas remain on the source.\n"
        } else {
            complete ? "Drain completed.\n" : "Drain is held. Retry the same drain confirmation.\n"
        }
        return CLIRunResult(standardOutput: text, exitCode: complete ? 0 : CLIExitCode.partialFailure.rawValue)
    }
}
