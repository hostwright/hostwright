import CryptoKit
import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightControlPlane
import HostwrightCore
import HostwrightHealth
import HostwrightManifest
import HostwrightReconciler
import HostwrightRuntime
import HostwrightScheduler
import HostwrightSecrets
import HostwrightState
import Synchronization

final class DaemonClusterLifecycleCommand: Sendable {
    private struct Confirmation: Codable, Equatable, Sendable {
        let clusterUUID: UUID
        let membershipEpoch: Int64
        let caFingerprint: String
        let certificateGeneration: Int64
        let placement: ClusterPlacementMap
        let workers: [WorkerOffer]
        let operationUUID: UUID
        let subject: String
        let manifestSHA256: String
        let commitment: ClusterPlanCommitment
        let timeoutSeconds: Int
        let parallelism: Int
        let controlManifestPath: String?
        let sourceManifestPath: String?
        let runtimeProvider: RuntimeProviderSelection?
    }

    private struct LegacyConfirmation: Decodable {
        let clusterUUID: UUID
        let membershipEpoch: Int64
        let caFingerprint: String
        let certificateGeneration: Int64
        let nodeUUID: UUID
        let offerUUID: UUID
        let operationUUID: UUID
        let fence: UUID
        let subject: String
        let manifestSHA256: String
        let nodePlanSHA256: String
        let timeoutSeconds: Int
        let parallelism: Int

        func upgraded(project: UUID, manifest: HostwrightManifest) throws -> Confirmation {
            let placement = ClusterPlacementMap(projectUUID: project, replicas: manifest.services.flatMap { service in
                (0..<service.replicas).map {
                    ClusterReplicaPlacement(serviceName: service.name, replicaIndex: $0, nodeUUID: nodeUUID, epoch: 1)
                }
            })
            let reference = try ClusterNodePlanReference(nodeUUID: nodeUUID, assignmentGeneration: 1, nodePlanSHA256: nodePlanSHA256)
            return Confirmation(
                clusterUUID: clusterUUID, membershipEpoch: membershipEpoch, caFingerprint: caFingerprint,
                certificateGeneration: certificateGeneration, placement: placement,
                workers: [WorkerOffer(nodeUUID: nodeUUID, assignmentUUID: offerUUID, fence: fence)],
                operationUUID: operationUUID, subject: subject, manifestSHA256: manifestSHA256,
                commitment: try ClusterPlanCommitment(nodePlans: [reference]), timeoutSeconds: timeoutSeconds, parallelism: parallelism,
                controlManifestPath: nil, sourceManifestPath: nil, runtimeProvider: nil
            )
        }
    }

    private struct WorkerOffer: Codable, Equatable, Sendable {
        let nodeUUID: UUID
        let assignmentUUID: UUID
        let fence: UUID
    }

    private struct NodeOutcome: Codable, Sendable {
        let nodeUUID: UUID
        let status: String
        var waitingPlacementID: UUID? = nil

        var succeeded: Bool { status == "succeeded" || status == "alreadySucceeded" }

        var journalOutcome: ClusterInitialUpJournal.Outcome {
            let outcome: ClusterInitialUpJournal.Outcome.Status = if succeeded {
                .executed
            } else if status == "interrupted" || status == "safeHold" {
                .held
            } else {
                status == "unconfirmed" ? .unreachable : .failed
            }
            return .init(status: outcome, result: status, waitingPlacementID: waitingPlacementID)
        }
    }

    private struct Progress: Codable {
        var nodeOutcomes: [NodeOutcome] = []
    }

    private struct Pending: Sendable {
        let confirmation: Confirmation
        let placementPins: [UUID: ClusterNodeRepository.PlacementPin]
        let publishedAt: Date
        let delegatedImageTrust: [String: ClusterDelegatedImageTrustBundle]?
    }

    private struct PendingPreviews: Sendable {
        var plans: [String: Pending] = [:]
        var revision: UInt64 = 0

        mutating func invalidate(_ refusal: ClusterWorkerPlanRefusal, project: UUID) -> UInt64 {
            revision &+= 1
            plans = plans.filter { _, pending in
                pending.confirmation.placement.projectUUID != project || pending.placementPins[refusal.nodeUUID] == nil
            }
            return revision
        }
    }

    private struct PreviewIdentity: Encodable {
        struct Worker: Encodable {
            let nodeUUID: UUID
            let pin: ClusterNodeRepository.PlacementPin
        }

        let clusterUUID: UUID
        let certificateGeneration: Int64
        let membershipEpoch: Int64
        let authoritySHA256: String
        let placement: ClusterPlacementMap
        let workers: [Worker]
        let manifestSHA256: String
        let subject: String
        let timeoutSeconds: Int
        let parallelism: Int
        let controlManifestPath: String?
        let sourceManifestPath: String?
        let runtimeProvider: RuntimeProviderSelection?
    }

    private struct Output: Encodable {
        struct Receipt: Encodable {
            let nodeUUID: UUID
            let outcome: ClusterInitialUpJournal.Outcome
        }

        let clusterPlanSHA256: String
        let operationUUID: UUID
        let nodeUUID: UUID?
        let status: String
        let nodeOutcomes: [NodeOutcome]
        let retryCommand: String
        let retryArguments: [String]?
        let placement: ClusterPlacementMap?
        let nodePlans: [ClusterNodePlanReference]?
        let projectUUID: UUID?
        let nodes: [Receipt]?
        let replannedFrom: ClusterWorkerPlanRefusal?
    }

    private let store: SQLiteStateStore
    private let dispatch: DaemonClusterWorkerLifecycleDispatch
    private let journal: ClusterInitialUpJournal
    private let authorization: DaemonClusterInitialUpAuthorization?
    let controlEnvironment: (@Sendable (String) -> CLIEnvironment)?
    private let placementPressureProbe: (any HostPressureProbe)?
    private let controlReadiness: ClusterAssignedLiveReadiness
    private let teardown: DaemonClusterDownCommand
    private let removal: DaemonClusterRemoveCommand
    private let starting: DaemonClusterStartCommand
    private let restarting: DaemonClusterRestartCommand
    private let running: DaemonClusterRunCommand
    private let pending = Mutex(PendingPreviews())

    init(
        store: SQLiteStateStore, links: DaemonClusterControlLinks,
        authorization: DaemonClusterInitialUpAuthorization? = nil,
        controlEnvironment: (@Sendable (String) -> CLIEnvironment)? = nil,
        placementPressureProbe: (any HostPressureProbe)? = nil,
        auditRecorder: (any ControlSecurityAuditRecording)? = nil,
        secretResolver: (@Sendable () -> any HostwrightSecretResolving)? = nil
    ) {
        self.store = store
        journal = ClusterInitialUpJournal(store: store)
        self.authorization = authorization
        self.controlEnvironment = controlEnvironment
        self.placementPressureProbe = placementPressureProbe
        controlReadiness = ClusterAssignedLiveReadiness(store: store)
        dispatch = DaemonClusterWorkerLifecycleDispatch(
            repository: ClusterWorkerRemovalRepository(store: store), links: links, imageTrustStore: store, auditRecorder: auditRecorder,
            secretDelivery: secretResolver.map { .init(store: store, resolver: $0) }
        )
        let teardownCommand = DaemonClusterDownCommand(store: store, dispatch: dispatch, authorization: authorization,
            controlEnvironment: controlEnvironment)
        teardown = teardownCommand
        removal = DaemonClusterRemoveCommand(store: store, dispatch: dispatch, authorization: authorization,
                                            controlEnvironment: controlEnvironment)
        let startCommand = DaemonClusterStartCommand(store: store, dispatch: dispatch, authorization: authorization,
            controlEnvironment: controlEnvironment)
        starting = startCommand
        restarting = DaemonClusterRestartCommand(store: store, dispatch: dispatch, authorization: authorization,
            teardown: teardownCommand, starting: startCommand)
        running = DaemonClusterRunCommand(store: store, dispatch: dispatch, authorization: authorization, controlEnvironment: controlEnvironment)
    }

    func runCleanup(_ request: ClusterCleanupRequest, caller: ClusterLifecycleCaller) async throws -> CLIRunResult? {
        try await removal.runCleanup(request, caller: caller)
    }

    func run(
        _ options: LifecycleCLIOptions, text: String, subject: String, caller: ClusterLifecycleCaller? = nil
    ) async throws -> CLIRunResult {
        if options.command == .down || options.command == .stop {
            return try await teardown.run(options, text: text, subject: subject, caller: caller)
        }
        if options.command == .rm {
            return try await removal.run(options, text: text, subject: subject, caller: caller)
        }
        if options.command == .start {
            return try await starting.run(options, text: text, subject: subject, caller: caller)
        }
        if options.command == .restart {
            return try await restarting.run(options, text: text, subject: subject, caller: caller)
        }
        if options.command == .run {
            return try await running.run(options, text: text, subject: subject, caller: caller)
        }
        if options.command == .update {
            let manifest = try ManifestValidator.validated(text)
            guard let name = manifest.project, let authorization, caller?.actor.identifier == subject,
                  let project = UUID(uuidString: HostwrightResourceUUID.legacy(kind: "project", identifier: "project-\(name)")) else {
                throw HostwrightDiagnostic(code: .daemonDenied, message: "Cluster update requires an authenticated project.")
            }
            let operatorFence = try authorization.rollingUpdateFence(options, project: project, caller: caller)
            let local = controlEnvironment?(subject)
            let collector = local.map { environment in
                ClusterAssignedReadinessCollection(store: store, runtime: environment.runtimeAdapterForProvider,
                    probe: { [controlReadiness] in try await controlReadiness.sample($0) })
            }
            let update = DaemonClusterRollingUpdatePreview(store: store, journal: journal, dispatch: dispatch, roster: .init(store: store),
                                                           controlReadiness: collector, controlEnvironment: local)
            if options.dryRun {
                return try await update.run(options, project: project, desired: manifest, operatorFence: operatorFence)
            }
            return try await StateUpgradeService(store: store).withSerializedLifecycleMutation {
                try await update.run(options, project: project, desired: manifest, operatorFence: operatorFence)
            }
        }
        guard options.command == .up, options.cluster, options.serviceNames.isEmpty, options.stateDatabasePath == nil,
              options.workloadProfileID == nil,
              options.dryRun == (options.confirmationPlanSHA256 == nil),
              (1...300).contains(options.timeoutSeconds),
              let authority = try dispatch.repository.controlAuthority(),
              let identity = try ClusterNodeRepository(store: store).localControlIdentity(),
              identity.nodeUUID == authority.controlNodeUUID else {
            throw HostwrightDiagnostic(code: .daemonInvalid, message: "Cluster up requires a complete manifest, managed state, and initialized control membership.")
        }
        let manifest = try ManifestValidator.validated(text)
        guard let name = manifest.project else { throw ClusterPlanCommitmentError.invalidNodeSet }
        let canonical = try ManifestCanonicalEncoder.encode(manifest)
        let requestedProvider = options.runtimeProvider == .automatic ? nil : options.runtimeProvider
        let projectID = "project-\(name)"
        let project = UUID(uuidString: HostwrightResourceUUID.legacy(kind: "project", identifier: projectID))!
        let key = "cluster-initial-up:\(project.uuidString.lowercased())"
        if let result = try await DaemonClusterScaleDown(store: store, dispatch: dispatch, authorization: authorization,
            controlEnvironment: controlEnvironment)
            .runIfNeeded(options, project: project, desired: manifest, canonical: canonical, subject: subject, caller: caller) { return result }
        let manifestSHA256 = SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined()
        if let digest = options.confirmationPlanSHA256 {
            return try await StateUpgradeService(store: store).withSerializedLifecycleMutation {
                try await confirm(
                    digest, options: options, manifest: manifest, canonical: canonical, project: project, key: key,
                    manifestSHA256: manifestSHA256, subject: subject, caller: caller
                )
            }
        }
        try requireCurrentUp(project: project)
        if let saved = try journal.load(project: project) {
            guard saved.options.matches(authority), saved.options.subject == subject, saved.inputs.manifestSHA256 == manifestSHA256,
                  saved.options.runtimeProvider == requestedProvider,
                  try daemonClusterControlManifestMatches(saved.options.controlManifestPath, options: options, caller: caller),
                  saved.options.timeoutSeconds == options.timeoutSeconds, saved.options.parallelism == options.parallelism else {
                throw ClusterPlanCommitmentError.confirmationMismatch
            }
            let outcomes = saved.outcomes.map { node, outcome in
                NodeOutcome(nodeUUID: node, status: outcome.result ?? (outcome.status == .executed ? "alreadySucceeded" : outcome.status.rawValue),
                            waitingPlacementID: outcome.waitingPlacementID)
            }.sorted { $0.nodeUUID.uuidString < $1.nodeUUID.uuidString }
            let complete = saved.outcomes.values.allSatisfy { $0.status == .executed }
            return try render(digest: saved.planSHA256, operation: saved.operationUUID, status: complete ? "alreadySucceeded" : "incomplete",
                              nodes: outcomes, options: options, success: complete, projectUUID: project, savedOutcomes: saved.outcomes)
        }
        guard try store.operationGroups.latest(groupIdempotencyKey: key) == nil else {
            throw HostwrightDiagnostic(code: .daemonConflict, message: "This project already has a confirmed cluster up. Retry its exact plan digest.")
        }
        try requireNoStandaloneProject(projectID)
        let admissions = try ManifestSchedulerAdmissionBridge.map(
            manifest: manifest, subjectID: subject, controlHostNodeID: authority.controlNodeUUID
        )
        for admission in admissions { try admission.requireRuntimeAdmission(clusterDisruptionValidated: true) }
        let now = Date()
        var revision = pending.withLock { $0.revision }
        let pressure = placementPressureProbe.map {
            SchedulerPressureAuthorityCoordinator(probe: $0, repository: store.schedulerAdmissions, clock: { now })
        }
        let roster = try ClusterLifecycleSchedulerNodes(store: store).snapshot(
            input: SchedulerEngineInput(pendingWorkloads: [], nodes: []), identity: identity,
            provider: "unreported", runtime: "unreported", now: now, pressure: pressure
        )
        var candidates = roster.input.nodes.filter {
            $0.nodeID != authority.controlNodeUUID && dispatch.links.link(for: $0.nodeID) != nil
        }
        if controlEnvironment != nil, let control = roster.input.nodes.first(where: { $0.nodeID == authority.controlNodeUUID }) {
            candidates.append(control)
        }
        func candidate(_ nodes: [SchedulerNode]) async throws -> Pending {
            let constrained = try DaemonClusterVolumePlacement.constrain(
                manifest: manifest, projectUUID: project, projectID: projectID, store: store, admissions: admissions, candidates: nodes
            )
            let secretServices = Set(manifest.services.filter {
                !$0.secretEnv.isEmpty && !$0.clusterControlHostFeatures.contains(.fileSecret)
            }.map(\.name))
            let protectedWorkloads = Set(admissions.filter { secretServices.contains($0.serviceName) }.map(\.workloadID))
            let policy = ClusterSecretPolicyRepository(store: store)
            let permitted = try Set(constrained.nodes.compactMap { node -> UUID? in
                guard !protectedWorkloads.isEmpty, dispatch.secretDelivery != nil, authorization != nil,
                      try policy.allowsInitialPlacement(node.nodeID, projectUUID: project, projectName: name, now: now) else { return nil }
                return node.nodeID
            })
            let input = try DaemonClusterSecretPlacement.restrict(
                workloads: constrained.workloads, nodes: constrained.nodes, protectedWorkloads: protectedWorkloads, allowed: permitted.contains
            )
            let workloads = if let provider = requestedProvider?.explicitProviderID {
                try input.workloads.map { try LifecycleSchedulerWorkloads.providerWorkload($0, providerID: provider) }
            } else { input.workloads }
            let proposed = try Self.makePlacement(
                project: project, admissions: admissions, workloads: workloads, candidates: input.nodes,
                missingSecretPlacementGrant: !protectedWorkloads.isEmpty && permitted.isEmpty
            )
            let placed = Set(proposed.replicas.map(\.nodeUUID))
            let placement = ClusterPlacementMap(projectUUID: project, replicas: proposed.replicas, nodeMetadata: input.nodes
                .filter { placed.contains($0.nodeID) }.map { .init($0.snapshot) })
            do {
                _ = try placement.volumeBindings(for: manifest)
            } catch ClusterPlacementError.volumeCoLocationRequired(let volumes) {
                let names = volumes.map { "'\($0)'" }.joined(separator: ", ")
                throw HostwrightDiagnostic(code: .unsafeExposure,
                    message: "Named volumes \(names) require all of their workloads to run on one node.")
            }
            let workerNodes = Set(placement.replicas.map(\.nodeUUID)).sorted { $0.uuidString < $1.uuidString }
            let controlPath = try workerNodes.contains(authority.controlNodeUUID)
                ? daemonClusterControlManifestPath(options.manifestPath, caller: caller) : nil
            let sourcePath = controlPath ?? (try? daemonClusterControlManifestPath(options.manifestPath, caller: caller))
            let selection = Dictionary(uniqueKeysWithValues: nodes.map { ($0.nodeID, $0) })
            let selected = try workerNodes.map { node in
                guard let report = roster.reports[node], let metadata = roster.metadataDigests[node],
                      let name = selection[node]?.snapshot.labels["hostwright.io/node"] else {
                    throw SchedulerAdmissionError.staleInput(field: "cluster-placement")
                }
                return PreviewIdentity.Worker(nodeUUID: node, pin: .init(name: name, metadataDigest: metadata, report: report))
            }
            let placementPins = Dictionary(uniqueKeysWithValues: selected.map { ($0.nodeUUID, $0.pin) })
            let previewIdentity = PreviewIdentity(clusterUUID: authority.clusterUUID, certificateGeneration: authority.authorityGeneration,
                membershipEpoch: authority.membershipEpoch, authoritySHA256: authority.authoritySHA256, placement: placement,
                workers: selected, manifestSHA256: manifestSHA256, subject: subject, timeoutSeconds: options.timeoutSeconds,
                parallelism: options.parallelism, controlManifestPath: controlPath, sourceManifestPath: sourcePath, runtimeProvider: requestedProvider)
            let snapshotSHA = SHA256.hash(data: try ControlPlaneCanonicalJSON.encode(previewIdentity)).map { String(format: "%02x", $0) }.joined()
            let operation = try Self.previewUUID(kind: "cluster-up-operation", identity: snapshotSHA)
            let workers = try workerNodes.map { node in
                let identity = "\(operation):\(node)"
                return try WorkerOffer(nodeUUID: node, assignmentUUID: Self.previewUUID(kind: "cluster-up-assignment", identity: identity),
                                       fence: Self.previewUUID(kind: "cluster-up-fence", identity: identity))
            }
            let offers = try Self.makeOffers(workers: workers, placement: placement, canonical: canonical)
            let planControl: ((ClusterWorkerPlanSliceRequest, ClusterWorkerRemovalAuthority) throws -> LifecyclePlan)?
            if let controlPath, let controlEnvironment {
                let local = ClusterWorkerLifecyclePlanning(environment: controlEnvironment(subject))
                planControl = { request, authority in
                    guard let offer = request.offer else { throw ClusterAssignmentStateError.invalidBinding }
                    let localOptions = LifecycleCLIOptions(command: .up, manifestPath: controlPath, dryRun: true,
                        runtimeProvider: request.runtimeProvider ?? .automatic, timeoutSeconds: request.timeoutSeconds, parallelism: request.parallelism)
                    return try local.previewControlUp(options: localOptions, offer: offer, operationUUID: request.operationUUID,
                                                      assignmentGenerations: request.assignmentGenerations, authority: authority)
                }
            } else {
                planControl = nil
            }
            let preview: DaemonClusterWorkerLifecycleDispatch.Preview
            do {
                preview = try await dispatch.preview(
                    offers: offers, operationUUID: operation, command: .up,
                    timeoutSeconds: options.timeoutSeconds, parallelism: options.parallelism, subject: subject,
                    runtimeProvider: requestedProvider, planControl: planControl
                )
            } catch let refusal as ClusterWorkerPlanRefusal {
                try? store.events.recordClusterPlanningRefusal(operation: operation, worker: refusal.nodeUUID, reason: refusal.reason)
                throw refusal
            }
            let confirmation = Confirmation(
                clusterUUID: authority.clusterUUID, membershipEpoch: authority.membershipEpoch,
                caFingerprint: authority.authoritySHA256, certificateGeneration: authority.authorityGeneration,
                placement: placement, workers: workers, operationUUID: operation,
                subject: subject, manifestSHA256: manifestSHA256, commitment: preview.commitment,
                timeoutSeconds: options.timeoutSeconds, parallelism: options.parallelism, controlManifestPath: controlPath,
                sourceManifestPath: sourcePath, runtimeProvider: requestedProvider
            )
            return Pending(confirmation: confirmation, placementPins: placementPins, publishedAt: now,
                           delegatedImageTrust: preview.delegatedImageTrust)
        }

        let selected: Pending
        let replannedFrom: ClusterWorkerPlanRefusal?
        do {
            selected = try await candidate(candidates)
            replannedFrom = nil
        } catch let refusal as ClusterWorkerPlanRefusal {
            revision = pending.withLock { $0.invalidate(refusal, project: project) }
            guard refusal.reason.excludesNodeFromReplan else {
                throw HostwrightDiagnostic(code: .daemonUnavailable, message: Self.describe(refusal))
            }
            do {
                selected = try await candidate(candidates.filter { $0.nodeID != refusal.nodeUUID })
                replannedFrom = refusal
            } catch is CancellationError {
                throw CancellationError()
            } catch let alternate as ClusterWorkerPlanRefusal {
                _ = pending.withLock { $0.invalidate(alternate, project: project) }
                throw HostwrightDiagnostic(code: .daemonUnavailable, message: "\(Self.describe(refusal)) \(Self.describe(alternate))")
            } catch {
                throw HostwrightDiagnostic(code: .daemonUnavailable,
                    message: "\(Self.describe(refusal)) No alternate placement could be verified.")
            }
        }
        let confirmation = selected.confirmation
        let digest = confirmation.commitment.clusterPlanSHA256
        try pending.withLock { state in
            guard state.revision == revision else {
                throw HostwrightDiagnostic(code: .daemonConflict, message: "A concurrent worker refusal changed placement. Run a new cluster Up dry run.")
            }
            state.plans = state.plans.filter { now.timeIntervalSince($0.value.publishedAt) < 600 }
            if let previous = state.plans[digest] {
                guard previous.confirmation == confirmation, previous.placementPins == selected.placementPins else {
                    throw ClusterPlanCommitmentError.confirmationMismatch
                }
            } else if state.plans.count >= 16 {
                throw HostwrightDiagnostic(code: .daemonConflict, message: "There are too many pending cluster plans.")
            }
            state.plans[digest] = Pending(
                confirmation: confirmation, placementPins: selected.placementPins, publishedAt: now,
                delegatedImageTrust: state.plans[digest]?.delegatedImageTrust ?? selected.delegatedImageTrust
            )
        }
        return try render(
            digest: digest, operation: confirmation.operationUUID, status: "planned",
            nodes: confirmation.workers.map { NodeOutcome(nodeUUID: $0.nodeUUID, status: "planned") }, options: options,
            placement: confirmation.placement, nodePlans: confirmation.commitment.nodePlans, projectUUID: project,
            replannedFrom: replannedFrom
        )
    }

    private static func describe(_ refusal: ClusterWorkerPlanRefusal) -> String {
        "Worker \(refusal.nodeUUID.uuidString.lowercased()) refused the preview (\(refusal.reason.rawValue))."
    }

    private func confirm(
        _ digest: String, options: LifecycleCLIOptions, manifest: HostwrightManifest, canonical: String,
        project: UUID, key: String, manifestSHA256: String, subject: String, caller: ClusterLifecycleCaller?
    ) async throws -> CLIRunResult {
        try requireCurrentUp(project: project)
        if let entry = try journal.load(project: project) {
            guard entry.options.subject == subject, entry.planSHA256 == digest, entry.inputs.manifestSHA256 == manifestSHA256,
                  (entry.options.runtimeProvider ?? .automatic) == options.runtimeProvider,
                  try daemonClusterControlManifestMatches(entry.options.controlManifestPath, options: options, caller: caller),
                  entry.options.timeoutSeconds == options.timeoutSeconds, entry.options.parallelism == options.parallelism else {
                throw ClusterPlanCommitmentError.confirmationMismatch
            }
            return try await replay(entry, options: options)
        }
        let groups = store.operationGroups
        let existing = try groups.latest(groupIdempotencyKey: key)
        let confirmation: Confirmation
        let delegatedImageTrust: [String: ClusterDelegatedImageTrustBundle]?
        let placementPins: [UUID: ClusterNodeRepository.PlacementPin]
        if let existing {
            placementPins = [:]
            delegatedImageTrust = nil
            guard existing.planHash == digest, existing.groupKind == "cluster-initial-up",
                  existing.status == .active || existing.status == .succeeded else {
                throw ClusterPlanCommitmentError.confirmationMismatch
            }
            let intent = Data(existing.intentJSONRedacted.utf8)
            do {
                confirmation = try JSONDecoder().decode(Confirmation.self, from: intent)
            } catch DecodingError.keyNotFound {
                confirmation = try JSONDecoder().decode(LegacyConfirmation.self, from: intent).upgraded(project: project, manifest: manifest)
            }
        } else {
            guard let saved = pending.withLock({ $0.plans[digest] }), Date().timeIntervalSince(saved.publishedAt) < 600 else {
                throw ClusterPlanCommitmentError.confirmationMismatch
            }
            confirmation = saved.confirmation
            delegatedImageTrust = saved.delegatedImageTrust
            placementPins = saved.placementPins
        }
        guard confirmation.subject == subject, confirmation.manifestSHA256 == manifestSHA256,
              (confirmation.runtimeProvider ?? .automatic) == options.runtimeProvider,
              confirmation.placement.projectUUID == project, confirmation.commitment.clusterPlanSHA256 == digest,
              confirmation.controlManifestPath == nil || controlEnvironment != nil,
              try daemonClusterControlManifestMatches(confirmation.controlManifestPath, options: options, caller: caller),
              try daemonClusterControlManifestMatches(confirmation.sourceManifestPath, options: options, caller: caller),
              confirmation.timeoutSeconds == options.timeoutSeconds, confirmation.parallelism == options.parallelism else {
            throw ClusterPlanCommitmentError.confirmationMismatch
        }
        if let existing {
            let operation = confirmation.operationUUID.uuidString.lowercased()
            guard existing.id == operation, existing.operationID == operation else {
                throw ClusterPlanCommitmentError.confirmationMismatch
            }
            if existing.status == .succeeded {
                return try render(
                    digest: digest, operation: confirmation.operationUUID, status: "alreadySucceeded",
                    nodes: confirmation.workers.map { NodeOutcome(nodeUUID: $0.nodeUUID, status: "alreadySucceeded") },
                    options: options, projectUUID: project
                )
            }
        }
        let offers = try Self.makeOffers(workers: confirmation.workers, placement: confirmation.placement, canonical: canonical)
        let preview = try dispatch.restore(
            offers: offers, operationUUID: confirmation.operationUUID, timeoutSeconds: confirmation.timeoutSeconds,
            parallelism: confirmation.parallelism, commitment: confirmation.commitment, expectedClusterSHA256: digest,
            clusterUUID: confirmation.clusterUUID, membershipEpoch: confirmation.membershipEpoch,
            authoritySHA256: confirmation.caFingerprint, authorityGeneration: confirmation.certificateGeneration,
            delegatedImageTrust: delegatedImageTrust, includesControl: confirmation.controlManifestPath != nil,
            runtimeProvider: confirmation.runtimeProvider
        )
        let operationID = confirmation.operationUUID.uuidString.lowercased()
        guard let group = existing else {
            guard let projectName = manifest.project else { throw ClusterPlanCommitmentError.invalidNodeSet }
            try requireNoStandaloneProject("project-\(projectName)")
            guard let inputs = offers.values.first?.inputs else { throw ClusterPlanCommitmentError.invalidNodeSet }
            let assignments = try Dictionary(uniqueKeysWithValues: confirmation.commitment.nodePlans.map { reference in
                guard let offer = offers[reference.nodeUUID] else { throw ClusterPlanCommitmentError.invalidNodeSet }
                return (reference.nodeUUID, try offer.confirmed(nodePlanSHA256: reference.nodePlanSHA256))
            })
            let authority = preview.authority
            let recovery = try authorization?.capture(
                caller, subject: subject, project: project, digest: digest,
                timeoutSeconds: options.timeoutSeconds, parallelism: options.parallelism, runtimeProvider: options.runtimeProvider
            )
            try dispatch.requireSecretPolicies(preview, permitsSecretDelivery: recovery != nil)
            let volumes = try confirmation.placement.volumeBindings(for: manifest)
            let entry: ClusterInitialUpJournal.Entry
            do {
                entry = try pending.withLock { state in
                    // A refusal and a confirmed journal admission must have a defined order.
                    guard let approval = state.plans[digest], approval.confirmation == confirmation,
                          approval.placementPins == placementPins, approval.delegatedImageTrust == delegatedImageTrust,
                          Date().timeIntervalSince(approval.publishedAt) < 600 else {
                        throw ClusterPlanCommitmentError.confirmationMismatch
                    }
                    return try journal.begin(
                        operation: confirmation.operationUUID, project: project, planSHA256: digest, inputs: inputs,
                        options: .init(authority: authority, subject: subject, timeoutSeconds: options.timeoutSeconds,
                                       parallelism: options.parallelism, recoveryAuthorization: recovery,
                                       delegatedImageTrust: delegatedImageTrust, controlManifestPath: confirmation.controlManifestPath,
                                       sourceManifestPath: confirmation.sourceManifestPath, runtimeProvider: confirmation.runtimeProvider),
                        assignments: assignments, placementPins: placementPins, authority: authority,
                        volumeBindings: volumes.isEmpty ? nil : (localProjectID: "project-\(projectName)", owners: volumes)
                    )
                }
            } catch ClusterVolumeTopologyError.conflictingBinding(let volume) {
                _ = pending.withLock { $0.plans.removeValue(forKey: digest) }
                throw HostwrightDiagnostic(code: .daemonConflict,
                    message: "Named volume '\(volume)' changed ownership. Run a new cluster Up dry run.")
            } catch SchedulerAdmissionError.staleInput(field: "cluster-placement") {
                _ = pending.withLock { $0.plans.removeValue(forKey: digest) }
                throw HostwrightDiagnostic(code: .daemonConflict, message: "Worker placement changed. Run a new cluster Up dry run.")
            }
            _ = pending.withLock { $0.plans.removeValue(forKey: digest) }
            return try await replay(entry, options: options)
        }
        let progress = if group.checkpoint == "confirmed", group.verificationJSONRedacted == "{}" {
            Progress()
        } else {
            try JSONDecoder().decode(Progress.self, from: Data(group.verificationJSONRedacted.utf8))
        }
        let outcomes = try await execute(preview, digest: digest, previous: progress.nodeOutcomes, subject: confirmation.subject) { _, outcomes, _ in
            let evidence = try String(decoding: ControlPlaneCanonicalJSON.encode(Progress(nodeOutcomes: outcomes)), as: UTF8.self)
            try groups.recordCheckpoint(
                groupID: operationID, expectedFencingToken: group.fencingToken, checkpoint: "worker-outcome",
                verificationJSONRedacted: evidence, updatedAt: ISO8601DateFormatter().string(from: Date())
            )
        }
        let success = outcomes.count == confirmation.workers.count && outcomes.allSatisfy(\.succeeded)
        if success {
            try groups.finish(
                groupID: operationID, status: .succeeded, checkpoint: "verified",
                manualRecoveryHintRedacted: "", updatedAt: ISO8601DateFormatter().string(from: Date()), metadataJSONRedacted: "{}"
            )
        }
        let status = outcomes.count == 1 ? outcomes[0].status : (success ? "succeeded" : "incomplete")
        return try render(
            digest: digest, operation: confirmation.operationUUID, status: status,
            nodes: outcomes, options: options, success: success, projectUUID: project
        )
    }

    private func replay(_ entry: ClusterInitialUpJournal.Entry, options: LifecycleCLIOptions) async throws -> CLIRunResult {
        try requireCurrentUp(project: entry.projectUUID)
        guard let authority = try dispatch.repository.controlAuthority(), entry.options.matches(authority) else {
            throw DaemonClusterWorkerLifecycleDispatch.DispatchError.controlUnavailable
        }
        let offers = try entry.assignments.mapValues { binding in
            try ClusterAssignmentOffer(
                assignmentUUID: binding.assignmentUUID, projectUUID: binding.projectUUID, generation: binding.generation,
                fencingToken: binding.fencingToken, inputs: entry.inputs
            )
        }
        let nodePlans = try entry.assignments.map { node, binding in
            try ClusterNodePlanReference(nodeUUID: node, assignmentGeneration: binding.generation, nodePlanSHA256: binding.nodePlanSHA256)
        }
        let preview = try dispatch.restore(
            offers: offers, operationUUID: entry.operationUUID, timeoutSeconds: entry.options.timeoutSeconds,
            parallelism: entry.options.parallelism, nodePlans: nodePlans, expectedClusterSHA256: entry.planSHA256, authority: authority,
            delegatedImageTrust: entry.options.delegatedImageTrust, includesControl: entry.options.controlManifestPath != nil,
            runtimeProvider: entry.options.runtimeProvider
        )
        let previous = entry.outcomes.compactMap { node, outcome in
            outcome.result.map { NodeOutcome(nodeUUID: node, status: $0, waitingPlacementID: outcome.waitingPlacementID) }
        }
        if !previous.isEmpty, previous.count == entry.assignments.count, previous.allSatisfy(\.succeeded) {
            return try render(digest: entry.planSHA256, operation: entry.operationUUID, status: "alreadySucceeded",
                              nodes: previous.map { NodeOutcome(nodeUUID: $0.nodeUUID, status: "alreadySucceeded") }, options: options, projectUUID: entry.projectUUID)
        }
        let requireAuthorization: @Sendable () throws -> Void = { [authorization] in
            try self.requireCurrentUp(project: entry.projectUUID)
            _ = try authorization?.require(entry)
        }
        let control: DaemonClusterWorkerLifecycleDispatch.ControlCallbacks?
        if let controlEnvironment, let path = entry.options.controlManifestPath {
            let environment = controlEnvironment(entry.options.subject)
            let local = ClusterWorkerLifecyclePlanning(environment: environment)
            let collector = ClusterAssignedReadinessCollection(store: store, runtime: environment.runtimeAdapterForProvider,
                probe: { [controlReadiness] in try await controlReadiness.sample($0) })
            control = .init(collect: { targets, binding, operation in
                try await collector.collectControlUp(targets, binding: binding, operation: operation, authority: authority,
                                                     authorize: requireAuthorization)
            }, execute: { request, binding, evidence in
                let options = LifecycleCLIOptions(command: .up, manifestPath: path, confirmationPlanSHA256: binding.nodePlanSHA256,
                    dryRun: false, runtimeProvider: entry.options.runtimeProvider ?? .automatic,
                    timeoutSeconds: entry.options.timeoutSeconds, parallelism: entry.options.parallelism)
                let result = try await local.executeControlUp(options: options, binding: binding, operationUUID: request.operationUUID,
                    assignmentGenerations: request.assignmentGenerations, authority: authority, controlEvidence: evidence,
                    authorize: requireAuthorization)
                return try DaemonWorkerLifecycleExecution.sliceResult(result, operation: request.operationUUID, store: self.store)
            })
        } else {
            control = nil
        }
        let outcomes = try await execute(preview, digest: entry.planSHA256, previous: previous, subject: entry.options.subject,
                                         permitsSecretDelivery: entry.options.recoveryAuthorization != nil && authorization != nil,
                                         requireAuthorization: requireAuthorization, control: control) { reported, _, latencyMilliseconds in
            try journal.record(operation: entry.operationUUID, project: entry.projectUUID, node: reported.nodeUUID,
                               outcome: reported.journalOutcome, authority: authority, latencyMilliseconds: latencyMilliseconds)
        }
        let success = outcomes.count == entry.assignments.count && outcomes.allSatisfy(\.succeeded)
        let status = outcomes.count == 1 ? outcomes[0].status : (success ? "succeeded" : "incomplete")
        return try render(digest: entry.planSHA256, operation: entry.operationUUID, status: status,
                          nodes: outcomes, options: options, success: success, projectUUID: entry.projectUUID)
    }

    private func requireCurrentUp(project: UUID) throws {
        guard try !journal.hasUnfinishedDrain(project: project) else {
            throw HostwrightDiagnostic(code: .daemonConflict, message: "A confirmed drain is in progress for this project.")
        }
        guard try !journal.hasTeardown(project: project) else {
            throw HostwrightDiagnostic(code: .daemonConflict, message: "A confirmed cluster Down superseded this Up operation.")
        }
    }

    private func execute(
        _ preview: DaemonClusterWorkerLifecycleDispatch.Preview, digest: String, previous: [NodeOutcome], subject: String,
        permitsSecretDelivery: Bool = false, requireAuthorization: @escaping @Sendable () throws -> Void = {},
        control: DaemonClusterWorkerLifecycleDispatch.ControlCallbacks? = nil,
        record: (NodeOutcome, [NodeOutcome], UInt64?) throws -> Void
    ) async throws -> [NodeOutcome] {
        guard Set(previous.map(\.nodeUUID)).count == previous.count else { throw ClusterAssignmentStateError.invalidBinding }
        var outcomes = Dictionary(uniqueKeysWithValues: previous.map { ($0.nodeUUID, $0) })
        let completed = Set(previous.filter(\.succeeded).map(\.nodeUUID))
        let waiting = Dictionary(uniqueKeysWithValues: previous.compactMap { outcome in
            outcome.waitingPlacementID.map { (outcome.nodeUUID, $0) }
        })
        _ = try await dispatch.execute(preview, confirmation: digest, completed: completed, waiting: waiting,
                                       subject: subject, permitsSecretDelivery: permitsSecretDelivery, requireAuthorization: requireAuthorization, control: control) { outcome in
            let reported = NodeOutcome(nodeUUID: outcome.nodeUUID, status: outcome.result?.status.rawValue ?? "unconfirmed",
                                       waitingPlacementID: outcome.result?.waitingPlacementID)
            outcomes[outcome.nodeUUID] = reported
            try record(reported, outcomes.values.sorted { $0.nodeUUID.uuidString < $1.nodeUUID.uuidString }, outcome.latencyMilliseconds)
        }
        return outcomes.values.sorted { $0.nodeUUID.uuidString < $1.nodeUUID.uuidString }
    }

    func runRecovery() async {
        await DaemonClusterRecoveryLoop.run { try await recover(after: $0) }
    }

    func runGatewayDNS() async {
        guard let authorization, let controlEnvironment else { return }
        await DaemonClusterControlDNS(store: store, dispatch: dispatch, authorization: authorization, environment: controlEnvironment).run()
    }

    func recover(after cursor: UUID?) async throws -> UUID? {
        guard let authorization, let authority = try dispatch.repository.controlAuthority() else { return nil }
        let page = try journal.recoveryProjects(after: cursor, authority: authority)
        for project in page.projects {
            try Task.checkCancellation()
            do {
                try await StateUpgradeService(store: store).withSerializedLifecycleMutation(lockWaitMilliseconds: 250) {
                    guard let entry = try journal.load(project: project), entry.options.matches(authority),
                          entry.outcomes.values.contains(where: { $0.status != .executed }) else { return }
                    let options = try authorization.require(entry)
                    _ = try await replay(entry, options: options)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // A stale assignment or an unavailable worker must not prevent another project from recovering.
                try Task.checkCancellation()
            }
        }
        return page.hasMore ? page.projects.last : nil
    }

    private func requireNoStandaloneProject(_ projectID: String) throws {
        do {
            _ = try store.desiredStates.loadProject(id: projectID)
            throw HostwrightDiagnostic(code: .daemonConflict, message: "This project has standalone ownership. Cluster up requires an explicit placement migration.")
        } catch StateStoreError.notFound {}
    }

    private static func makeOffers(
        workers: [WorkerOffer], placement: ClusterPlacementMap, canonical: String
    ) throws -> [UUID: ClusterAssignmentOffer] {
        guard Set(workers.map(\.nodeUUID)).count == workers.count else {
            throw ClusterPlanCommitmentError.invalidNodeSet
        }
        let map = try String(decoding: ControlPlaneCanonicalJSON.encode(placement), as: UTF8.self)
        let inputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: canonical, canonicalPlacementMapJSON: map)
        return try Dictionary(uniqueKeysWithValues: workers.map { worker in
            (worker.nodeUUID, try ClusterAssignmentOffer(
                assignmentUUID: worker.assignmentUUID, projectUUID: placement.projectUUID, generation: 1,
                fencingToken: worker.fence, inputs: inputs
            ))
        })
    }

    private static func previewUUID(kind: String, identity: String) throws -> UUID {
        guard let value = UUID(uuidString: HostwrightResourceUUID.legacy(kind: kind, identifier: identity)) else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        return value
    }

    private func render(
        digest: String, operation: UUID, status: String, nodes: [NodeOutcome], options: LifecycleCLIOptions, success: Bool = true,
        placement: ClusterPlacementMap? = nil, nodePlans: [ClusterNodePlanReference]? = nil, projectUUID: UUID? = nil,
        savedOutcomes: [UUID: ClusterInitialUpJournal.Outcome]? = nil, replannedFrom: ClusterWorkerPlanRefusal? = nil
    ) throws -> CLIRunResult {
        let path = "'" + options.manifestPath.replacingOccurrences(of: "'", with: "'\\''") + "'"
        var arguments = ["up", options.manifestPath, "--cluster", "--confirm-plan", digest,
                         "--timeout", String(options.timeoutSeconds), "--parallelism", String(options.parallelism)] + options.manifestPinArguments
        if options.runtimeProvider != .automatic { arguments += ["--runtime-provider", options.runtimeProvider.rawValue] }
        if options.output == .json { arguments += ["--output", "json"] }
        let retry = "hostwright up \(path) " + arguments.dropFirst(2).joined(separator: " ")
        let output = Output(
            clusterPlanSHA256: digest, operationUUID: operation, nodeUUID: nodes.count == 1 ? nodes[0].nodeUUID : nil,
            status: status, nodeOutcomes: nodes, retryCommand: retry,
            retryArguments: placement == nil ? arguments : nil,
            placement: placement, nodePlans: nodePlans, projectUUID: projectUUID,
            nodes: placement == nil ? nodes.map { node in
                .init(nodeUUID: node.nodeUUID, outcome: savedOutcomes?[node.nodeUUID] ?? node.journalOutcome)
            } : nil, replannedFrom: replannedFrom
        )
        let rendered: String
        switch options.output {
        case .json:
            rendered = try String(decoding: ControlPlaneCanonicalJSON.encode(output), as: UTF8.self)
        case .text:
            let summaries = nodes.map { "Worker \($0.nodeUUID.uuidString.lowercased()) \($0.status)" }
            let replan = replannedFrom.map { ["\(Self.describe($0)) The plan uses a revised placement."] } ?? []
            rendered = (replan + ["Cluster plan \(digest)"] + summaries + [retry]).joined(separator: "\n")
        }
        return CLIRunResult(standardOutput: rendered + "\n", exitCode: success ? 0 : 1)
    }
}
