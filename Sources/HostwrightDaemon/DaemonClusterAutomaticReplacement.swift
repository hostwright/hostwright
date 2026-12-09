import Foundation
import HostwrightCLI
import HostwrightControlPlane
import HostwrightCore
import HostwrightCluster
import HostwrightManifest
import HostwrightReconciler
import HostwrightState

struct DaemonClusterAutomaticReplacement: Sendable {
    private let store: SQLiteStateStore
    private let journal: ClusterInitialUpJournal
    private let dispatch: DaemonClusterWorkerLifecycleDispatch
    private let admission: DaemonClusterDrainAdmission
    private let controlEnvironment: (@Sendable (String) -> CLIEnvironment)?
    private let controlReadiness: ClusterAssignedLiveReadiness

    init(
        store: SQLiteStateStore, links: DaemonClusterControlLinks, auditRecorder: (any ControlSecurityAuditRecording)? = nil,
        controlEnvironment: (@Sendable (String) -> CLIEnvironment)? = nil
    ) {
        self.store = store
        self.controlEnvironment = controlEnvironment
        controlReadiness = ClusterAssignedLiveReadiness(store: store)
        journal = ClusterInitialUpJournal(store: store)
        dispatch = DaemonClusterWorkerLifecycleDispatch(repository: ClusterWorkerRemovalRepository(store: store), links: links,
            auditRecorder: auditRecorder)
        admission = DaemonClusterDrainAdmission(store: store, links: links, auditRecorder: auditRecorder,
            controlEnvironment: controlEnvironment)
    }

    func status(project: UUID, source: UUID, output: CLIOutputFormat) throws -> CLIRunResult {
        guard let authority = try dispatch.repository.controlAuthority(),
              let progress = try journal.replacementProgress(project: project, source: source, authority: authority) else {
            throw HostwrightDiagnostic(code: .daemonConflict, message: "The worker has no saved automatic replacement for this project.")
        }
        if output == .json {
            return CLIRunResult(standardOutput: String(decoding: try ControlPlaneCanonicalJSON.encode(progress), as: UTF8.self) + "\n")
        }
        return CLIRunResult(standardOutput: "Replacement \(progress.operationUUID.uuidString.lowercased()) is \(progress.status). Source stop is \(progress.sourceStopStatus).\n")
    }

    func run() async {
        await DaemonClusterRecoveryLoop.run { try await recover(after: $0) }
    }

    func recover(after cursor: UUID?) async throws -> UUID? {
        guard let authority = try dispatch.repository.controlAuthority() else { return nil }
        let page = try journal.replacementRecoveryProjects(after: cursor, authority: authority)
        for project in page.projects {
            try Task.checkCancellation()
            do {
                try await StateUpgradeService(store: store).withSerializedLifecycleMutation(lockWaitMilliseconds: 250) {
                    if let saved = try journal.loadReplacement(project: project, authority: authority) {
                        try await resume(saved, authority: authority)
                    } else if let saved = try await admission.reserveAutomaticReplacement(project: project, authority: authority) {
                        try await resume(saved, authority: authority)
                    }
                }
            } catch {
                // An isolated or stale project must not prevent another project from recovering.
                try Task.checkCancellation()
            }
        }
        return page.more ? page.projects.last : nil
    }

    private func resume(_ saved: ClusterInitialUpJournal.SavedReplacement, authority: ClusterWorkerRemovalAuthority) async throws {
        if saved.destinationsExecuted, saved.peersVerified {
            try await cleanSource(saved, authority: authority)
        } else {
            guard try ClusterAutoReplacementPolicy(store: store).enabled(authority: authority) else { return }
            try await activate(saved, authority: authority)
        }
    }

    private func activate(_ saved: ClusterInitialUpJournal.SavedReplacement, authority: ClusterWorkerRemovalAuthority) async throws {
        let reservation = saved.reservation
        let project = saved.previous.projectUUID
        let requireReceipt: @Sendable () throws -> Void = {
            try Task.checkCancellation()
            guard let current = try journal.loadReplacement(project: project, authority: authority),
                  current.reservation == reservation, current.inputs == saved.inputs,
                  current.delegatedImageTrust == saved.delegatedImageTrust else {
                throw ClusterAssignmentStateError.staleAssignment
            }
            let roster = ClusterNodeRepository(store: store)
            for destination in reservation.destinations where current.outcomes[destination.node]?.status != .executed {
                guard let node = try roster.load(nameOrUUID: destination.node.uuidString), let report = node.capacity,
                      let metadata = try node.placementMetadataDigest(), ClusterLifecycleSchedulerNodes.exclusionReason(node) == nil,
                      destination.pin.permitsDrainReplay(with: .init(name: node.name, metadataDigest: metadata, report: report))
                else { throw ClusterAssignmentStateError.staleAssignment }
            }
        }
        let requireActivation: @Sendable () throws -> Void = {
            guard try ClusterAutoReplacementPolicy(store: store).enabled(authority: authority) else {
                throw ClusterAssignmentStateError.staleAssignment
            }
            try requireReceipt()
        }
        for peer in reservation.peers where saved.outcomes[peer.node]?.status != .executed {
            guard let predecessor = saved.previous.assignments[peer.node] else { throw ClusterAssignmentStateError.invalidBinding }
            let link = try currentLink(peer.node, leaf: peer.serverSHA256, authority: authority)
            let request = try ClusterWorkerPlanSliceRequest(
                targetNodeUUID: peer.node, operationUUID: reservation.destinationOperation, offer: offer(peer.binding, saved.inputs),
                command: .stop, timeoutSeconds: saved.previous.options.timeoutSeconds, parallelism: 1,
                assignmentGenerations: [peer.node: peer.binding.generation],
                supersededStop: .init(predecessor: predecessor, previousOperationUUID: saved.previous.operationUUID, retainsLocalPlacements: true)
            )
            let requirePeerReceipt: @Sendable () throws -> Void = {
                try requireReceipt()
                guard dispatch.links.areCurrent([link]) else { throw ClusterAssignmentStateError.staleAssignment }
                try dispatch.requireEnrolledWorkers([link], authority: authority)
            }
            let result = try await dispatch.executeRemoteSlice(request, on: link, confirmation: peer.binding.nodePlanSHA256,
                timeout: .seconds(saved.previous.options.timeoutSeconds), subject: saved.previous.options.subject,
                authorizeReply: requirePeerReceipt) {
                    try requireActivation()
                    try requirePeerReceipt()
                }
            guard result.status == .succeeded || result.status == .alreadySucceeded else { return }
            guard try dispatch.links.recordIfCurrent(link, {
                try journal.recordReplacementParticipant(saved, node: peer.node, operation: result.operationUUID,
                    planSHA256: result.nodePlanSHA256, leaf: peer.serverSHA256, outcome: .init(status: .executed), authority: authority)
            }) else { return }
        }
        guard let current = try journal.loadReplacement(project: project, authority: authority), current.peersVerified else { return }
        let bindings = Dictionary(uniqueKeysWithValues: reservation.destinations.map { ($0.node, $0.binding) }
            + reservation.peers.map { ($0.node, $0.binding) })
        let preview = try dispatch.restoreReplacement(offers: bindings.mapValues { try offer($0, current.inputs) },
            reservation: reservation, timeoutSeconds: saved.previous.options.timeoutSeconds,
            parallelism: saved.previous.options.parallelism, authority: authority, delegatedImageTrust: saved.delegatedImageTrust)
        let completed = Set(current.outcomes.filter { $0.value.status == .executed }.keys)
        let waiting = current.outcomes.compactMapValues(\.waitingPlacementID)
        let control: DaemonClusterWorkerLifecycleDispatch.ControlCallbacks?
        if let path = reservation.controlManifestPath {
            guard let controlEnvironment else { throw ClusterAssignmentStateError.invalidAuthority }
            let environment = controlEnvironment(saved.previous.options.subject)
            let local = ClusterWorkerLifecyclePlanning(environment: environment)
            let collector = controlCollector(environment)
            control = .init(collect: { targets, binding, operation in
                try await collector.collectControlUp(targets, binding: binding, operation: operation, authority: authority,
                    authorize: requireActivation)
            }, execute: { request, binding, evidence in
                let options = LifecycleCLIOptions(command: .up, manifestPath: path, confirmationPlanSHA256: binding.nodePlanSHA256,
                    dryRun: false, timeoutSeconds: request.timeoutSeconds, parallelism: request.parallelism)
                let result = try await local.executeControlUp(options: options, binding: binding, operationUUID: request.operationUUID,
                    assignmentGenerations: request.assignmentGenerations, authority: authority, controlEvidence: evidence,
                    authorize: requireActivation)
                return try DaemonWorkerLifecycleExecution.sliceResult(result, operation: request.operationUUID, store: store)
            })
        } else {
            control = nil
        }
        _ = try await dispatch.execute(preview, confirmation: reservation.destinationPlanSHA256, completed: completed,
            waiting: waiting, subject: saved.previous.options.subject, requireAuthorization: requireActivation,
            requireReceiptAuthorization: requireReceipt, control: control) { outcome in
                guard let target = reservation.destinations.first(where: { $0.node == outcome.nodeUUID }),
                      let result = outcome.result else { return }
                let status: ClusterInitialUpJournal.Outcome.Status = switch result.status {
                case .succeeded, .alreadySucceeded: .executed
                case .safeHold: .held
                case .compensated: .failed
                case .interrupted: .pending
                }
                try journal.recordReplacementParticipant(saved, node: target.node, operation: result.operationUUID,
                    planSHA256: result.nodePlanSHA256, leaf: target.serverSHA256,
                    outcome: .init(status: status, result: result.status.rawValue, waitingPlacementID: result.waitingPlacementID),
                    authority: authority)
            }
    }

    private func cleanSource(_ saved: ClusterInitialUpJournal.SavedReplacement, authority: ClusterWorkerRemovalAuthority) async throws {
        let reservation = saved.reservation
        let source = reservation.loss.source
        let roster = ClusterNodeRepository(store: store)
        guard let node = try roster.load(nameOrUUID: source.uuidString), node.condition == "Ready",
              node.lastHeartbeatAtMilliseconds.map({ $0 > reservation.loss.heartbeatAtMilliseconds }) == true,
              let link = try? currentLink(source, leaf: reservation.loss.sourceServerSHA256, authority: authority) else { return }
        let offer = try ClusterAssignmentOffer(assignmentUUID: reservation.sourceAssignment, projectUUID: saved.previous.projectUUID,
            generation: reservation.sourceGeneration, fencingToken: reservation.sourceFence, inputs: saved.inputs)
        let request = try ClusterWorkerPlanSliceRequest(
            targetNodeUUID: source, operationUUID: reservation.sourceOperation, offer: offer, command: .stop,
            timeoutSeconds: saved.previous.options.timeoutSeconds, parallelism: 1, assignmentGenerations: [source: offer.generation],
            supersededStop: .init(predecessor: reservation.loss.predecessor, previousOperationUUID: reservation.loss.previousOperation)
        )
        let digest: String
        if let persisted = saved.sourceStopSHA256 {
            digest = persisted
        } else {
            digest = try await dispatch.planRemoteSlice(request, on: link, authority: authority,
                subject: saved.previous.options.subject, timeout: .seconds(5))
            guard try dispatch.links.recordIfCurrent(link, {
                try journal.recordReplacementSourcePlan(saved, planSHA256: digest, authority: authority)
            }) else { return }
        }
        let readiness = try await destinationReadiness(saved, authority: authority)
        let participants = readiness.links + [link]
        let requireFreshReadiness: @Sendable () throws -> Void = {
            try Task.checkCancellation()
            guard Int64(try ClusterEnrolledLinkHandshake.milliseconds()) <= readiness.expiresAt else {
                throw ClusterAssignmentStateError.staleAssignment
            }
        }
        let result = try await dispatch.executeRemoteSlice(request, on: link, confirmation: digest,
            timeout: .seconds(saved.previous.options.timeoutSeconds), subject: saved.previous.options.subject) {
            try requireFreshReadiness()
            guard self.dispatch.links.areCurrent(participants),
                  let current = try self.journal.loadReplacement(project: saved.previous.projectUUID, authority: authority),
                  current.reservation == reservation, current.sourceStopSHA256 == digest,
                  current.destinationsExecuted, current.peersVerified else { throw ClusterAssignmentStateError.staleAssignment }
        }
        guard result.status == .succeeded || result.status == .alreadySucceeded, result.nodePlanSHA256 == digest else { return }
        let binding = try offer.confirmed(nodePlanSHA256: digest)
        let finalPlan: String
        if reservation.retainsSource {
            let manifest = try ManifestValidator.validated(saved.inputs.canonicalManifest)
            let placements = try JSONDecoder().decode(ClusterPlacementMap.self, from: Data(saved.inputs.canonicalPlacementMapJSON.utf8))
            let graph = try ClusterReplicaActionGraph(manifest: manifest, placements: placements, controlNodeUUID: authority.controlNodeUUID)
            let entries = reservation.destinations.map { ($0.node, $0.binding) } + reservation.peers.map { ($0.node, $0.binding) } + [(source, binding)]
            let plans = try entries.map {
                try ClusterNodePlanReference(nodeUUID: $0.0, assignmentGeneration: $0.1.generation, nodePlanSHA256: $0.1.nodePlanSHA256)
            }
            let edges = graph.dependencies.filter { $0.dependent.nodeUUID != $0.prerequisite.nodeUUID }
            finalPlan = try ClusterPlanCommitment(nodePlans: plans, crossNodeDependencyEdges: Array(edges)).clusterPlanSHA256
        } else {
            finalPlan = reservation.destinationPlanSHA256
        }
        _ = try dispatch.links.recordIfCurrent(link, requiring: readiness.links) {
            try requireFreshReadiness()
            try journal.finishReplacement(saved, sourceBinding: binding, operation: result.operationUUID, finalPlanSHA256: finalPlan, authority: authority)
        }
    }

    private func destinationReadiness(
        _ saved: ClusterInitialUpJournal.SavedReplacement, authority: ClusterWorkerRemovalAuthority
    ) async throws -> (links: [DaemonClusterControlLinks.Link], expiresAt: Int64) {
        let project = saved.previous.projectUUID
        let old = try JSONDecoder().decode(ClusterPlacementMap.self, from: Data(saved.previous.inputs.canonicalPlacementMapJSON.utf8))
        let replacement = try JSONDecoder().decode(ClusterPlacementMap.self, from: Data(saved.inputs.canonicalPlacementMapJSON.utf8))
        let original = Set(old.replicas)
        let moved = Dictionary(grouping: replacement.replicas.filter { !original.contains($0) }, by: \.nodeUUID)
        var links: [DaemonClusterControlLinks.Link] = []
        var expiresAt = Int64.max
        for destination in saved.reservation.destinations {
            try Task.checkCancellation()
            let link = try destination.serverSHA256.map { try currentLink(destination.node, leaf: $0, authority: authority) }
            guard let replicas = moved[destination.node], !replicas.isEmpty else { throw ClusterAssignmentStateError.invalidBinding }
            let targets = try replicas.map { replica in
                guard let placement = UUID(uuidString: replica.placementID(projectUUID: project)) else {
                    throw ClusterAssignmentStateError.invalidBinding
                }
                return try ClusterDependencyTarget(projectUUID: project, nodeUUID: destination.node, placementID: placement,
                    placementEpoch: replica.epoch, assignmentGeneration: destination.binding.generation)
            }
            for offset in stride(from: 0, to: targets.count, by: 256) {
                let batch = Array(targets[offset..<min(offset + 256, targets.count)])
                let facts: [ClusterDependencyFact]
                if let link {
                    facts = try await dispatch.collectReadiness(
                        .init(targetNodeUUID: destination.node, operationUUID: saved.reservation.destinationOperation,
                              binding: destination.binding, targets: batch), on: link, timeout: .seconds(5)
                    )
                } else {
                    guard destination.node == authority.controlNodeUUID, let controlEnvironment else {
                        throw ClusterAssignmentStateError.invalidAuthority
                    }
                    let collector = controlCollector(controlEnvironment(saved.previous.options.subject))
                    facts = try await collector.collectControlUp(batch, binding: destination.binding,
                        operation: saved.reservation.destinationOperation, authority: authority) {
                            try Task.checkCancellation()
                            guard try journal.loadReplacement(project: project, authority: authority)?.reservation == saved.reservation else {
                                throw ClusterAssignmentStateError.staleAssignment
                            }
                        }
                }
                let now = Int64(try ClusterEnrolledLinkHandshake.milliseconds())
                guard facts.count == batch.count, Set(facts.map(\.target)) == Set(batch),
                      facts.allSatisfy({ fact in
                          fact.clusterOperationUUID == saved.reservation.destinationOperation && fact.state == .ready && fact.resourceUUID != nil
                              && fact.observedAtMilliseconds >= now - ClusterDependencyFactRepository.maximumReadyAgeMilliseconds
                              && fact.observedAtMilliseconds <= now + ClusterDependencyFactRepository.maximumClockLeadMilliseconds
                      }) else { throw ClusterAssignmentStateError.staleAssignment }
                for fact in facts {
                    expiresAt = min(expiresAt, fact.observedAtMilliseconds + ClusterDependencyFactRepository.maximumReadyAgeMilliseconds)
                }
            }
            if let link { links.append(link) }
        }
        return (links, expiresAt)
    }

    private func controlCollector(_ environment: CLIEnvironment) -> ClusterAssignedReadinessCollection {
        ClusterAssignedReadinessCollection(store: store, runtime: environment.runtimeAdapterForProvider,
            allowRecordingInventory: environment.clusterWorkerResetRuntimeMode.allowsRecordingInventory,
            probe: { [controlReadiness] in try await controlReadiness.sample($0) })
    }

    private func currentLink(_ node: UUID, leaf: String, authority: ClusterWorkerRemovalAuthority) throws -> DaemonClusterControlLinks.Link {
        let link = try dispatch.currentLink(node: node, authority: authority)
        guard link.target.serverSHA256 == leaf else { throw ClusterAssignmentStateError.staleAssignment }
        return link
    }

    private func offer(_ binding: ClusterAssignmentBinding, _ inputs: ClusterAssignmentRecoveryInputs) throws -> ClusterAssignmentOffer {
        try ClusterAssignmentOffer(assignmentUUID: binding.assignmentUUID, projectUUID: binding.projectUUID, generation: binding.generation,
                                   fencingToken: binding.fencingToken, inputs: inputs)
    }
}
