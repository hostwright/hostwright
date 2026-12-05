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
import Synchronization

final class DaemonClusterLifecycleCommand: Sendable {
    private struct Confirmation: Codable, Sendable {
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
                commitment: try ClusterPlanCommitment(nodePlans: [reference]), timeoutSeconds: timeoutSeconds, parallelism: parallelism
            )
        }
    }

    private struct WorkerOffer: Codable, Sendable {
        let nodeUUID: UUID
        let assignmentUUID: UUID
        let fence: UUID
    }

    private struct NodeOutcome: Codable, Sendable {
        let nodeUUID: UUID
        let status: String
        var waitingPlacementID: UUID? = nil

        var succeeded: Bool { status == "succeeded" || status == "alreadySucceeded" }
    }

    private struct Progress: Codable {
        var nodeOutcomes: [NodeOutcome] = []
    }

    private struct Pending: Sendable {
        let confirmation: Confirmation
        let publishedAt: Date
    }

    private struct Output: Encodable {
        let clusterPlanSHA256: String
        let operationUUID: UUID
        let nodeUUID: UUID?
        let status: String
        let nodeOutcomes: [NodeOutcome]
        let retryCommand: String
    }

    private let store: SQLiteStateStore
    private let dispatch: DaemonClusterWorkerLifecycleDispatch
    private let pending = Mutex<[String: Pending]>([:])

    init(store: SQLiteStateStore, links: DaemonClusterControlLinks) {
        self.store = store
        dispatch = DaemonClusterWorkerLifecycleDispatch(repository: ClusterWorkerRemovalRepository(store: store), links: links)
    }

    func run(_ options: LifecycleCLIOptions, text: String, subject: String) async throws -> CLIRunResult {
        guard options.command == .up, options.cluster, options.serviceNames.isEmpty, options.stateDatabasePath == nil,
              options.runtimeProvider == .automatic, options.workloadProfileID == nil,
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
        let projectID = "project-\(name)"
        let project = UUID(uuidString: HostwrightResourceUUID.legacy(kind: "project", identifier: projectID))!
        let key = "cluster-initial-up:\(project.uuidString.lowercased())"
        let manifestSHA256 = SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined()
        if let digest = options.confirmationPlanSHA256 {
            return try await StateUpgradeService(store: store).withSerializedLifecycleMutation {
                try await confirm(
                    digest, options: options, manifest: manifest, canonical: canonical, project: project, key: key,
                    manifestSHA256: manifestSHA256, subject: subject
                )
            }
        }
        guard try store.operationGroups.latest(groupIdempotencyKey: key) == nil else {
            throw HostwrightDiagnostic(code: .daemonConflict, message: "This project already has a confirmed cluster up. Retry its exact plan digest.")
        }
        try requireNoStandaloneProject(projectID)
        let admissions = try ManifestSchedulerAdmissionBridge.map(
            manifest: manifest, subjectID: subject, controlHostNodeID: authority.controlNodeUUID
        )
        for admission in admissions { try admission.requireRuntimeAdmission() }
        let now = Date()
        let roster = try ClusterLifecycleSchedulerNodes(store: store).snapshot(
            input: SchedulerEngineInput(pendingWorkloads: [], nodes: []), identity: identity,
            provider: "unreported", runtime: "unreported", now: now
        )
        let candidates = roster.input.nodes.filter {
            $0.nodeID != authority.controlNodeUUID && dispatch.links.link(for: $0.nodeID) != nil
        }
        let placement = try Self.makePlacement(project: project, admissions: admissions, candidates: candidates)
        let operation = UUID()
        let workers = Set(placement.replicas.map(\.nodeUUID)).sorted { $0.uuidString < $1.uuidString }.map { node in
            WorkerOffer(nodeUUID: node, assignmentUUID: UUID(), fence: UUID())
        }
        let offers = try Self.makeOffers(workers: workers, placement: placement, canonical: canonical)
        let preview = try await dispatch.preview(
            offers: offers, operationUUID: operation, command: .up,
            timeoutSeconds: options.timeoutSeconds, parallelism: options.parallelism
        )
        let digest = preview.commitment.clusterPlanSHA256
        let confirmation = Confirmation(
            clusterUUID: authority.clusterUUID, membershipEpoch: authority.membershipEpoch,
            caFingerprint: authority.authoritySHA256, certificateGeneration: authority.authorityGeneration,
            placement: placement, workers: workers, operationUUID: operation,
            subject: subject, manifestSHA256: manifestSHA256, commitment: preview.commitment,
            timeoutSeconds: options.timeoutSeconds, parallelism: options.parallelism
        )
        try pending.withLock { entries in
            entries = entries.filter { now.timeIntervalSince($0.value.publishedAt) < 600 }
            guard entries.count < 16 else {
                throw HostwrightDiagnostic(code: .daemonConflict, message: "There are too many pending cluster plans.")
            }
            entries[digest] = Pending(confirmation: confirmation, publishedAt: now)
        }
        return try render(
            digest: digest, operation: operation, status: "planned",
            nodes: workers.map { NodeOutcome(nodeUUID: $0.nodeUUID, status: "planned") }, options: options
        )
    }

    private func confirm(
        _ digest: String, options: LifecycleCLIOptions, manifest: HostwrightManifest, canonical: String,
        project: UUID, key: String, manifestSHA256: String, subject: String
    ) async throws -> CLIRunResult {
        let groups = store.operationGroups
        let existing = try groups.latest(groupIdempotencyKey: key)
        let confirmation: Confirmation
        if let existing {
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
            guard let saved = pending.withLock({ $0[digest] }), Date().timeIntervalSince(saved.publishedAt) < 600 else {
                throw ClusterPlanCommitmentError.confirmationMismatch
            }
            confirmation = saved.confirmation
        }
        guard confirmation.subject == subject, confirmation.manifestSHA256 == manifestSHA256,
              confirmation.placement.projectUUID == project, confirmation.commitment.clusterPlanSHA256 == digest,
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
                    options: options
                )
            }
        }
        let offers = try Self.makeOffers(workers: confirmation.workers, placement: confirmation.placement, canonical: canonical)
        let preview = try dispatch.restore(
            offers: offers, operationUUID: confirmation.operationUUID, timeoutSeconds: confirmation.timeoutSeconds,
            parallelism: confirmation.parallelism, commitment: confirmation.commitment, expectedClusterSHA256: digest,
            clusterUUID: confirmation.clusterUUID, membershipEpoch: confirmation.membershipEpoch,
            authoritySHA256: confirmation.caFingerprint, authorityGeneration: confirmation.certificateGeneration
        )
        let now = ISO8601DateFormatter().string(from: Date())
        let operationID = confirmation.operationUUID.uuidString.lowercased()
        let group: OperationGroupRecord
        if let existing {
            group = existing
        } else {
            guard let projectName = manifest.project else { throw ClusterPlanCommitmentError.invalidNodeSet }
            try requireNoStandaloneProject("project-\(projectName)")
            let intent = try String(decoding: ControlPlaneCanonicalJSON.encode(confirmation), as: UTF8.self)
            group = OperationGroupRecord(
                id: operationID, operationID: operationID, groupKind: "cluster-initial-up", projectID: nil, serviceName: nil,
                plannedActionType: "up", status: .active, groupIdempotencyKey: key, planHash: digest, checkpoint: "confirmed",
                lockOwner: subject, lockExpiresAt: nil, rollbackAvailable: false, manualRecoveryHintRedacted: "",
                createdAt: now, updatedAt: now, metadataJSONRedacted: "{}", intentJSONRedacted: intent,
                verificationJSONRedacted: try String(decoding: ControlPlaneCanonicalJSON.encode(Progress()), as: UTF8.self)
            )
            guard try groups.acquire(group).acquired != nil else { throw ClusterPlanCommitmentError.confirmationMismatch }
            _ = pending.withLock { $0.removeValue(forKey: digest) }
        }
        var progress = if group.checkpoint == "confirmed", group.verificationJSONRedacted == "{}" {
            Progress()
        } else {
            try JSONDecoder().decode(Progress.self, from: Data(group.verificationJSONRedacted.utf8))
        }
        let completed = Set(progress.nodeOutcomes.filter(\.succeeded).map(\.nodeUUID))
        let waiting = Dictionary(uniqueKeysWithValues: progress.nodeOutcomes.compactMap { outcome in
            outcome.waitingPlacementID.map { (outcome.nodeUUID, $0) }
        })
        _ = try await dispatch.execute(preview, confirmation: digest, completed: completed, waiting: waiting) { outcome in
            let reported = NodeOutcome(
                nodeUUID: outcome.nodeUUID, status: outcome.result?.status.rawValue ?? "unconfirmed",
                waitingPlacementID: outcome.result?.waitingPlacementID
            )
            progress.nodeOutcomes.removeAll { $0.nodeUUID == outcome.nodeUUID }
            progress.nodeOutcomes.append(reported)
            progress.nodeOutcomes.sort { $0.nodeUUID.uuidString < $1.nodeUUID.uuidString }
            let evidence = try String(decoding: ControlPlaneCanonicalJSON.encode(progress), as: UTF8.self)
            try groups.recordCheckpoint(
                groupID: operationID, expectedFencingToken: group.fencingToken, checkpoint: "worker-outcome",
                verificationJSONRedacted: evidence, updatedAt: ISO8601DateFormatter().string(from: Date())
            )
        }
        let success = progress.nodeOutcomes.count == confirmation.workers.count && progress.nodeOutcomes.allSatisfy(\.succeeded)
        if success {
            try groups.finish(
                groupID: operationID, status: .succeeded, checkpoint: "verified",
                manualRecoveryHintRedacted: "", updatedAt: ISO8601DateFormatter().string(from: Date()), metadataJSONRedacted: "{}"
            )
        }
        let status = progress.nodeOutcomes.count == 1 ? progress.nodeOutcomes[0].status : (success ? "succeeded" : "incomplete")
        return try render(
            digest: digest, operation: confirmation.operationUUID, status: status,
            nodes: progress.nodeOutcomes, options: options, success: success
        )
    }

    private func requireNoStandaloneProject(_ projectID: String) throws {
        do {
            _ = try store.desiredStates.loadProject(id: projectID)
            throw HostwrightDiagnostic(code: .daemonConflict, message: "This project has standalone ownership. Cluster up requires an explicit placement migration.")
        } catch StateStoreError.notFound {}
    }

    private static func makePlacement(
        project: UUID, admissions: [ManifestSchedulerAdmission], candidates: [SchedulerNode]
    ) throws -> ClusterPlacementMap {
        let work = admissions.map(\.workload)
        guard !work.isEmpty, !candidates.isEmpty else {
            throw HostwrightDiagnostic(code: .daemonUnavailable, message: "No enrolled worker is available for this project.")
        }
        for candidate in candidates {
            let plan = try SchedulerEngine().plan(SchedulerEngineInput(pendingWorkloads: work, nodes: [candidate]))
            if plan.workloadDecisions.allSatisfy({ $0.chosenNodeID == candidate.nodeID }) {
                return ClusterPlacementMap(projectUUID: project, replicas: admissions.map {
                    ClusterReplicaPlacement(serviceName: $0.serviceName, replicaIndex: $0.replicaIndex, nodeUUID: candidate.nodeID, epoch: 1)
                })
            }
        }

        let plan = try SchedulerEngine().plan(SchedulerEngineInput(pendingWorkloads: work, nodes: candidates))
        let byWorkload = Dictionary(uniqueKeysWithValues: plan.workloadDecisions.compactMap { decision in
            decision.chosenNodeID.map { (decision.workloadID, $0) }
        })
        let replicas = try admissions.map { admission in
            guard let node = byWorkload[admission.workloadID] else {
                throw HostwrightDiagnostic(code: .daemonUnavailable, message: "Enrolled workers cannot admit every replica in this project.")
            }
            return ClusterReplicaPlacement(serviceName: admission.serviceName, replicaIndex: admission.replicaIndex, nodeUUID: node, epoch: 1)
        }
        return ClusterPlacementMap(projectUUID: project, replicas: replicas)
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

    private func render(
        digest: String, operation: UUID, status: String, nodes: [NodeOutcome], options: LifecycleCLIOptions, success: Bool = true
    ) throws -> CLIRunResult {
        let path = "'" + options.manifestPath.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let retry = "hostwright up \(path) --cluster --confirm-plan \(digest) --timeout \(options.timeoutSeconds) --parallelism \(options.parallelism)"
        let output = Output(
            clusterPlanSHA256: digest, operationUUID: operation, nodeUUID: nodes.count == 1 ? nodes[0].nodeUUID : nil,
            status: status, nodeOutcomes: nodes, retryCommand: retry
        )
        let rendered: String
        switch options.output {
        case .json:
            rendered = try String(decoding: ControlPlaneCanonicalJSON.encode(output), as: UTF8.self)
        case .text:
            let summaries = nodes.map { "Worker \($0.nodeUUID.uuidString.lowercased()) \($0.status)" }
            rendered = (["Cluster plan \(digest)"] + summaries + [retry]).joined(separator: "\n")
        }
        return CLIRunResult(standardOutput: rendered + "\n", exitCode: success ? 0 : 1)
    }
}
