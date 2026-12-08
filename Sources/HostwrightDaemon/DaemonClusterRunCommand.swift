import CryptoKit
import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightControlPlane
import HostwrightCore
import HostwrightManifest
import HostwrightReconciler
import HostwrightRuntime
import HostwrightState
import Synchronization

final class DaemonClusterRunCommand: Sendable {
    private struct Output: Encodable {
        let clusterPlanSHA256: String
        let operationUUID: UUID
        let projectUUID: UUID
        let nodeUUID: UUID
        let nodePlanSHA256: String
        let service: String
        let status: String
        let exitCode: Int32?
        let retryArguments: [String]
    }

    private let store: SQLiteStateStore
    private let dispatch: DaemonClusterWorkerLifecycleDispatch
    private let authorization: DaemonClusterInitialUpAuthorization?
    private let controlEnvironment: (@Sendable (String) -> CLIEnvironment)?
    private let journal: ClusterControlRunJournal
    private let pending = Mutex<[String: Proposal]>([:])

    init(
        store: SQLiteStateStore, dispatch: DaemonClusterWorkerLifecycleDispatch, authorization: DaemonClusterInitialUpAuthorization?,
        controlEnvironment: (@Sendable (String) -> CLIEnvironment)? = nil
    ) {
        self.store = store
        self.dispatch = dispatch
        self.authorization = authorization
        self.controlEnvironment = controlEnvironment
        journal = ClusterControlRunJournal(store: store)
    }

    func run(_ options: LifecycleCLIOptions, text: String, subject: String, caller: ClusterLifecycleCaller?) async throws -> CLIRunResult {
        let manifest = try ManifestValidator.validated(text)
        guard options.command == .run, options.cluster, options.serviceNames.count == 1, let service = options.serviceNames.first,
              options.stateDatabasePath == nil, options.runtimeProvider == .automatic, options.workloadProfileID == nil,
              options.operationIdempotencyKeySHA256 == nil, options.parallelism == 1,
              options.dryRun == (options.confirmationPlanSHA256 == nil),
              ContainerizationHelperRunPayload.timeoutRange.contains(Int64(options.timeoutSeconds)),
              let name = manifest.project, let authority = try dispatch.repository.controlAuthority(), let authorization,
              let project = UUID(uuidString: HostwrightResourceUUID.legacy(kind: "project", identifier: "project-\(name)")) else {
            throw HostwrightDiagnostic(code: .daemonInvalid, message: "Cluster Run requires an initialized cluster and one project service.")
        }
        let fence = try authorization.runFence(options, project: project, caller: caller)
        guard fence.subject == subject else { throw ClusterAssignmentStateError.invalidAuthority }
        let authorize: @Sendable () throws -> Void = {
            try Task.checkCancellation()
            try fence.validate()
        }
        try authorize()
        let canonical = try ManifestCanonicalEncoder.encode(manifest)
        let controlPath = controlEnvironment.flatMap { _ in try? daemonClusterControlManifestPath(options.manifestPath, caller: caller) }
        if let digest = options.confirmationPlanSHA256 {
            let saved = try await StateUpgradeService(store: store).withSerializedLifecycleMutation(lockWaitMilliseconds: 30_000) {
                try authorize()
                if let saved = try journal.load(project: project, confirmation: digest, authority: authority) {
                    try requireMatch(saved.plan, options: options, canonical: canonical, subject: subject, generation: fence.generation, controlPath: controlPath)
                    return saved
                }
                guard let proposal = pending.withLock({ $0[digest] }) else { throw Self.confirmationMismatch }
                try requireMatch(proposal.plan, options: options, canonical: canonical, subject: subject, generation: fence.generation, controlPath: controlPath)
                let candidates = try currentCandidates(project: project, canonical: canonical, authority: authority, controlPath: controlPath)
                guard (candidates.status == nil) == (proposal.plan.fresh == true),
                      candidates.links[proposal.plan.nodeUUID]?.session.worker.certificateSHA256 == proposal.plan.serverSHA256 else {
                    throw ClusterAssignmentStateError.staleAssignment
                }
                try DaemonClusterRunPlacement(store: store).requireCurrent(proposal.placement, manifest: manifest,
                    service: service, subject: subject, project: project, eligibleNodes: candidates.nodes)
                try authorize()
                let saved = try journal.begin(proposal.plan, confirmation: digest, authority: authority,
                    capacityInputs: proposal.placement.occupancy, assignedCharge: proposal.placement.assignedCharge)
                _ = pending.withLock { $0.removeValue(forKey: digest) }
                return saved
            }
            return try await resume(saved, options: options, canonical: canonical, authority: authority, authorize: authorize)
        }
        let proposal = try await preview(manifest, canonical: canonical, service: service, project: project,
            subject: subject, generation: fence.generation, timeoutSeconds: options.timeoutSeconds, authority: authority, controlPath: controlPath, authorize: authorize)
        let digest = try proposal.plan.sha256()
        try pending.withLock { approvals in
            let now = Self.milliseconds()
            approvals = approvals.filter { $0.value.plan.dispatchDeadlineMilliseconds > now }
            guard approvals.count < 64 else { throw ClusterAssignmentStateError.conflictingReplay }
            approvals[digest] = proposal
        }
        return try render(proposal.plan, receipt: nil, options: options)
    }

    private struct Proposal: Sendable {
        let plan: ClusterControlRunPlan
        let placement: DaemonClusterRunPlacement.Selection
    }

    private func preview(
        _ manifest: HostwrightManifest, canonical: String, service: String, project: UUID, subject: String, generation: Int,
        timeoutSeconds: Int, authority: ClusterWorkerRemovalAuthority, controlPath: String?, authorize: @escaping @Sendable () throws -> Void
    ) async throws -> Proposal {
        let candidates = try currentCandidates(project: project, canonical: canonical, authority: authority, controlPath: controlPath)
        let selection = try DaemonClusterRunPlacement(store: store).select(manifest: manifest, service: service, subject: subject,
            project: project, eligibleNodes: candidates.nodes)
        let operation = UUID()
        let fresh = candidates.status == nil
        let binding: ClusterAssignmentBinding
        let base: UUID
        if let status = candidates.status {
            guard let target = status.nodes[selection.nodeUUID] else { throw ClusterAssignmentStateError.staleAssignment }
            binding = target.binding
            base = target.operation
        } else {
            base = UUID()
            let map = ClusterPlacementMap(projectUUID: project, replicas: [
                .init(serviceName: service, replicaIndex: 0, nodeUUID: selection.nodeUUID, epoch: 1)
            ])
            let placement = try ControlPlaneCanonicalJSON.encode(map)
            let inputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: canonical,
                canonicalPlacementMapJSON: String(decoding: placement, as: UTF8.self))
            let offer = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: project, generation: 1,
                fencingToken: UUID(), inputs: inputs)
            let scope = "hostwright.cluster.run.offer.v1\n\(base.uuidString.lowercased())\n"
            let digest = SHA256.hash(data: Data(scope.utf8) + placement).map { String(format: "%02x", $0) }.joined()
            binding = try offer.confirmed(nodePlanSHA256: digest)
        }
        let bytes: String
        let server: String?
        let manifestPath: String?
        if selection.nodeUUID == authority.controlNodeUUID, let path = candidates.controlPath {
            let planner = ClusterWorkerRunPlanner(store: store, runtime: try controlRuntime(subject: subject))
            let preview: LifecyclePlan
            if fresh {
                preview = try await planner.previewFreshControl(operation: operation, base: base, binding: binding, canonicalManifest: canonical,
                    service: service, timeoutSeconds: timeoutSeconds, authority: authority, authorize: authorize)
            } else {
                preview = try await planner.previewControl(operation: operation, base: base, assignment: binding,
                    service: service, timeoutSeconds: timeoutSeconds, authority: authority, manifestPath: path, authorize: authorize)
            }
            bytes = try preview.canonicalJSON()
            server = nil
            manifestPath = path
        } else {
            guard let link = candidates.links[selection.nodeUUID] else { throw ClusterAssignmentStateError.staleAssignment }
            let request = try ClusterWorkerRunPreviewRequest(clusterUUID: authority.clusterUUID, nodeUUID: selection.nodeUUID,
                operationUUID: operation, baseOperationUUID: base, assignment: binding, service: service, timeoutSeconds: timeoutSeconds,
                freshManifest: fresh ? canonical : nil)
            bytes = try await link.session.previewRun(request, timeout: .seconds(20),
                recorder: dispatch.auditRecorder, subject: subject) { [dispatch] in
                try authorize()
                guard dispatch.links.areCurrent([link]) else { throw ClusterAssignmentStateError.invalidAuthority }
                try dispatch.requireEnrolledWorkers([link], authority: authority)
            }
            server = link.session.worker.certificateSHA256
            manifestPath = nil
        }
        let plan = try JSONDecoder().decode(LifecyclePlan.self, from: Data(bytes.utf8))
        guard try plan.canonicalJSON() == bytes, plan.command == .run, plan.providerID == .appleContainerization,
              plan.projectResourceUUID == project.uuidString.lowercased(), plan.projectName == manifest.project,
              plan.manifestSHA256 == binding.manifestSHA256, plan.clusterScope?.operationUUID == operation,
              plan.clusterScope?.nodeUUID == selection.nodeUUID, plan.clusterScope?.assignmentGeneration == binding.generation,
              plan.clusterScope?.placementMapSHA256 == binding.placementMapSHA256,
              let create = plan.nodes.first(where: { $0.action == .create }), create.timeoutSeconds == timeoutSeconds else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        let desired = try LifecycleRevisionCodec.decodeRedactedDesiredJSON(create.desiredSpecificationJSONRedacted)
        guard let image = desired.imageLock, desired.identity == ClusterWorkerRunIntent.identity(operationUUID: operation,
            projectName: plan.projectName, serviceName: service), image.nodeUUID == selection.nodeUUID else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        let ownership = RuntimeInventoryOwnershipEvidence(resourceUUID: create.resourceUUID, projectUUID: plan.projectResourceUUID,
            resourceGeneration: create.resourceGeneration, projectGeneration: plan.projectGeneration, providerID: plan.providerID,
            providerGeneration: plan.providerGeneration, fencingToken: create.fencingToken)
        let options = ClusterInitialUpJournal.Options(authority: authority, subject: subject, timeoutSeconds: timeoutSeconds, parallelism: 1,
            controlManifestPath: manifestPath)
        let approval = try ClusterControlRunPlan(operationUUID: operation, baseOperationUUID: base, assignment: binding,
            nodeUUID: selection.nodeUUID, projectName: plan.projectName, serviceName: service, ownership: ownership,
            nodePlanSHA256: plan.planSHA256, capabilitySHA256: plan.capabilitySHA256, imageDescriptorDigest: image.descriptorDigest,
            planJSON: bytes, authority: options, operatorGeneration: generation, serverSHA256: server,
            placementPin: selection.pin, charge: selection.charge, dispatchDeadlineMilliseconds: Self.milliseconds() + 300_000, fresh: fresh ? true : nil)
        try authorize()
        return Proposal(plan: approval, placement: selection)
    }

    private func resume(
        _ saved: ClusterControlRunJournal.Saved, options: LifecycleCLIOptions, canonical: String, authority: ClusterWorkerRemovalAuthority,
        authorize: @escaping @Sendable () throws -> Void
    ) async throws -> CLIRunResult {
        let plan = saved.plan
        if let receipt = saved.receipt {
            try authorize()
            return try render(plan, receipt: receipt, options: options)
        }
        try journal.requireRunnable(plan, authority: authority)
        if plan.nodeUUID == authority.controlNodeUUID {
            let lifecycle = try JSONDecoder().decode(LifecyclePlan.self, from: Data(plan.planJSON.utf8))
            let executor = ClusterWorkerRunExecutor(store: store, runtime: try controlRuntime(subject: plan.authority.subject))
            let phase = try? await executor.executeControl(plan, plan: lifecycle, authority: authority, canonicalManifest: plan.fresh == true ? canonical : nil,
                authorize: authorize)
            try authorize()
            guard case let .finished(receipt) = phase else { return try render(plan, receipt: nil, options: options) }
            return try render(plan, receipt: receipt, options: options)
        }
        guard let server = plan.serverSHA256 else { throw ClusterAssignmentStateError.invalidAuthority }
        let link = try dispatch.currentLink(node: plan.nodeUUID, authority: authority)
        let validate: @Sendable () throws -> Void = { [dispatch, journal] in
            try authorize()
            guard dispatch.links.areCurrent([link]), link.session.worker.certificateSHA256 == server else {
                throw ClusterAssignmentStateError.invalidAuthority
            }
            try journal.requireRunnable(plan, authority: authority)
        }
        let request = try ClusterWorkerRunRequest(clusterUUID: authority.clusterUUID, intent: plan.workerIntent(), planJSON: plan.planJSON,
            freshManifest: plan.fresh == true ? canonical : nil)
        let received: ClusterWorkerRunJournal.Receipt?
        do {
            received = try await link.session.executeRun(request, timeout: .seconds(plan.authority.timeoutSeconds + 30),
                recorder: dispatch.auditRecorder, subject: plan.authority.subject, authorize: validate)
        } catch {
            try authorize()
            return try render(plan, receipt: nil, options: options)
        }
        try validate()
        var verified: ClusterWorkerRunJournal.Receipt?
        if let received {
            let recorded = try dispatch.links.recordIfCurrent(link) {
                verified = try journal.finish(plan, receipt: received, authority: authority).receipt
            }
            guard recorded else { throw ClusterAssignmentStateError.invalidAuthority }
        }
        return try render(plan, receipt: verified, options: options)
    }

    private struct Candidates {
        let status: ClusterInitialUpJournal.ProjectStatus?
        let links: [UUID: DaemonClusterControlLinks.Link]
        let controlPath: String?
        let nodes: Set<UUID>
    }

    private func currentCandidates(
        project: UUID, canonical: String, authority: ClusterWorkerRemovalAuthority, controlPath: String?
    ) throws -> Candidates {
        let projects = ClusterInitialUpJournal(store: store)
        guard try !projects.hasUnsettledReplicaDisruptions(project: project) else {
            throw HostwrightDiagnostic(code: .daemonConflict, message: "A confirmed replica disruption is in progress for this project.")
        }
        guard let status = try projects.projectStatus(project: project, authority: authority) else {
            try journal.requireFreshRunProject(project, authority: authority)
            var links: [UUID: DaemonClusterControlLinks.Link] = [:]
            for link in dispatch.links.snapshot() {
                let node = link.target.nodeUUID
                links[node] = try? dispatch.currentLink(node: node, authority: authority)
            }
            var nodes = Set(links.keys)
            if controlPath != nil { nodes.insert(authority.controlNodeUUID) }
            return Candidates(status: nil, links: links, controlPath: controlPath, nodes: nodes)
        }
        guard ["up", "start"].contains(status.operationKind), status.inputs.canonicalManifest == canonical else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        var links: [UUID: DaemonClusterControlLinks.Link] = [:]
        for (node, target) in status.nodes where target.outcome == .executed && node != authority.controlNodeUUID {
            links[node] = try? dispatch.currentLink(node: node, authority: authority)
        }
        var nodes = Set(links.keys)
        var localPath: String?
        if let controlPath, let target = status.nodes[authority.controlNodeUUID], target.outcome == .executed,
           (try? journal.localAssignment(target.binding, operation: target.operation, authority: authority, manifestPath: controlPath)) != nil {
            localPath = controlPath
            nodes.insert(authority.controlNodeUUID)
        }
        return Candidates(status: status, links: links, controlPath: localPath, nodes: nodes)
    }

    private func controlRuntime(subject: String) throws -> AppleContainerizationRuntimeAdapter {
        guard let controlEnvironment,
              let runtime = try controlEnvironment(subject).runtimeAdapterForProvider(.appleContainerization) as? AppleContainerizationRuntimeAdapter else {
            throw HostwrightDiagnostic(code: .daemonUnavailable, message: "Cluster Run requires the native Containerization runtime.")
        }
        return runtime
    }

    private func requireMatch(
        _ plan: ClusterControlRunPlan, options: LifecycleCLIOptions, canonical: String, subject: String, generation: Int, controlPath: String?
    ) throws {
        let digest = SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined()
        guard plan.authority.subject == subject, plan.operatorGeneration == generation,
              plan.authority.controlManifestPath == nil || plan.authority.controlManifestPath == controlPath,
              plan.authority.timeoutSeconds == options.timeoutSeconds, plan.serviceName == options.serviceNames.first,
              plan.assignment.manifestSHA256 == digest else {
            throw Self.confirmationMismatch
        }
    }

    private func render(_ plan: ClusterControlRunPlan, receipt: ClusterWorkerRunJournal.Receipt?, options: LifecycleCLIOptions) throws -> CLIRunResult {
        let digest = try plan.sha256()
        let status = options.dryRun ? "planned" : receipt.map { $0.succeeded ? "executed" : "failed" } ?? "unconfirmed"
        let retry = ["run", options.manifestPath, "--cluster", "--service", plan.serviceName, "--confirm-plan", digest,
            "--timeout", String(plan.authority.timeoutSeconds), "--output", options.output.rawValue]
        let output = Output(clusterPlanSHA256: digest, operationUUID: plan.operationUUID, projectUUID: plan.assignment.projectUUID,
            nodeUUID: plan.nodeUUID, nodePlanSHA256: plan.nodePlanSHA256, service: plan.serviceName, status: status,
            exitCode: receipt?.exit?.initExit.exitCode, retryArguments: retry)
        let text = if options.output == .json {
            String(decoding: try ControlPlaneCanonicalJSON.encode(output), as: UTF8.self) + "\n"
        } else { "Cluster Run plan \(digest)\n\(plan.serviceName) on \(plan.nodeUUID.uuidString.lowercased()) \(status)\n" }
        return CLIRunResult(standardOutput: text, exitCode: (options.dryRun || receipt?.succeeded == true ? CLIExitCode.success : .partialFailure).rawValue)
    }

    private static var confirmationMismatch: HostwrightDiagnostic {
        HostwrightDiagnostic(code: .confirmationMismatch, message: "The confirmed cluster Run no longer matches its preview. Use the original retry arguments or preview Run again.")
    }

    private static func milliseconds() -> Int64 { Int64(Date().timeIntervalSince1970 * 1_000) }
}
