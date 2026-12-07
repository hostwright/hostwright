import CryptoKit
import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightControlPlane
import HostwrightCore
import HostwrightManifest
import HostwrightReconciler
import HostwrightState

struct DaemonClusterRollingUpdatePreview: Sendable {
    let store: SQLiteStateStore
    let journal: ClusterInitialUpJournal
    let dispatch: DaemonClusterWorkerLifecycleDispatch
    let roster: ClusterNodeRepository

    func run(
        _ options: LifecycleCLIOptions, project: UUID, desired: HostwrightManifest,
        operatorFence: (subject: String, generation: Int, validate: @Sendable () throws -> Void)
    ) async throws -> CLIRunResult {
        let authorize = operatorFence.validate
        try authorize()
        guard options.cluster, options.command == .update, options.dryRun == (options.confirmationPlanSHA256 == nil),
              options.serviceNames.isEmpty, options.stateDatabasePath == nil, options.runtimeProvider == .automatic,
              options.workloadProfileID == nil, options.workloadProfileSHA256 == nil,
              (1...300).contains(options.timeoutSeconds) else {
            throw HostwrightDiagnostic(code: .daemonInvalid, message: "Cluster update requires a complete manifest and managed state.")
        }
        guard let authority = try dispatch.repository.controlAuthority(), let entry = try journal.load(project: project),
              !entry.assignments.isEmpty, entry.options.matches(authority),
              entry.outcomes.values.allSatisfy({ $0.status == .executed }),
              try !journal.hasTeardown(project: project) else {
            throw Self.unsettledAssignment
        }
        let current = try ManifestValidator.validated(entry.inputs.canonicalManifest)
        let placement = try JSONDecoder().decode(ClusterPlacementMap.self, from: Data(entry.inputs.canonicalPlacementMapJSON.utf8))
        let canonical = try ManifestCanonicalEncoder.encode(desired)
        let manifestHash = SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined()
        let permits = ClusterDisruptionPermitRepository(store: store)
        let deadline = ContinuousClock.now + .seconds(options.timeoutSeconds)
        if let confirmation = options.confirmationPlanSHA256,
           let saved = try permits.authorizedWave(confirmation, operation: entry, authority: authority, now: Date()) {
            guard saved.approval.subjectID == operatorFence.subject, saved.approval.operatorGeneration == operatorFence.generation,
                  saved.approval.desiredManifestSHA256 == manifestHash, saved.approval.timeoutSeconds == options.timeoutSeconds,
                  saved.approval.parallelism == options.parallelism else { throw ClusterDisruptionPermitError.invalidScope }
            return try await execute(saved, entry: entry, authority: authority, canonical: canonical,
                replicas: placement.replicas, deadline: deadline, authorize: authorize, output: options.output)
        }
        guard try !journal.hasUnsettledDisruptions(project: project) else { throw Self.unsettledAssignment }
        guard Set(placement.replicas.map(\.nodeUUID)) == Set(entry.assignments.keys) else { throw Self.unsettledAssignment }
        let planner: ClusterRollingUpdatePlanner
        do {
            planner = try ClusterRollingUpdatePlanner(current: current, desired: desired, placements: placement,
                                                       controlNodeUUID: authority.controlNodeUUID)
        } catch ClusterRollingUpdatePlanner.Failure.placementRequirementsChanged {
            throw HostwrightDiagnostic(code: .unsafeExposure, message: "Cluster update preview requires unchanged placement requirements and dependencies.")
        }
        let requireCurrent: @Sendable () throws -> Void = {
            try Task.checkCancellation()
            try authorize()
            guard try dispatch.repository.controlAuthority() == authority, try journal.load(project: project) == entry,
                  try !journal.hasTeardown(project: project), try !journal.hasUnsettledDisruptions(project: project) else {
                throw Self.unsettledAssignment
            }
        }
        let sampled = try await observations(for: planner.observationReplicas, entry: entry, authority: authority,
                                             deadline: deadline, authorize: authorize)
        try requireCurrent()
        let now = Int64(Date().timeIntervalSince1970 * 1_000)
        var fresh: [ClusterReplicaPlacement: ClusterRollingUpdatePlanner.Observation] = [:]
        var planningInputs: [ClusterReplicaPlacement: (fact: ClusterDependencyFact, link: DaemonClusterControlLinks.Link)] = [:]
        var eligible = Set<UUID>()
        for worker in sampled {
            guard (try? dispatch.currentLink(node: worker.link.target.nodeUUID, authority: authority).id) == worker.link.id else { continue }
            if try isEligible(worker.link.target.nodeUUID) { eligible.insert(worker.link.target.nodeUUID) }
            for (replica, fact) in worker.facts {
                guard let resource = fact.resourceUUID, fact.state == .started || fact.state == .ready,
                      fact.observedAtMilliseconds <= now + ClusterDependencyFactRepository.maximumClockLeadMilliseconds,
                      fact.observedAtMilliseconds >= now - ClusterDependencyFactRepository.maximumReadyAgeMilliseconds else { continue }
                fresh[replica] = .init(resourceUUID: resource, available: fact.state == .ready)
                planningInputs[replica] = (fact, worker.link)
            }
        }
        let completed = try permits.completedReplacements(desiredManifestSHA256: manifestHash, operation: entry, authority: authority, now: Date())
        let completedPlacements = Dictionary(uniqueKeysWithValues: planner.observationReplicas.compactMap { replica in
            UUID(uuidString: replica.placementID(projectUUID: project)).flatMap { completed[$0] }.map { (replica, $0) }
        })
        let wave = try planner.nextWave(observations: fresh, eligibleNodes: eligible, parallelism: options.parallelism,
                                        completedReplacements: completedPlacements)
        var plans: [ClusterReplicaPlacement: (sha256: String, replacement: UUID)] = [:]
        for replica in wave.workers.flatMap(\.replicas) {
            let placement = replica.placement
            guard let input = planningInputs[placement], let binding = entry.assignments[placement.nodeUUID] else {
                throw ClusterAssignmentStateError.invalidBinding
            }
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { break }
            let request = try ClusterWorkerRollingUpdatePlanRequest(binding: binding, observation: input.fact, canonicalManifest: canonical)
            do {
                let plan = try await input.link.session.planRollingUpdate(
                    request, timeout: min(remaining, .seconds(7)), recorder: dispatch.auditRecorder, subject: operatorFence.subject
                ) {
                    try requireCurrent()
                    guard try dispatch.currentLink(node: placement.nodeUUID, authority: authority).id == input.link.id else {
                        throw ClusterAssignmentStateError.staleAssignment
                    }
                }
                guard try dispatch.currentLink(node: placement.nodeUUID, authority: authority).id == input.link.id else { continue }
                plans[placement] = (plan.planSHA256, plan.replacementResourceUUID)
            } catch {
                try requireCurrent()
            }
        }
        try requireCurrent()
        if !plans.isEmpty {
            let cutoff = Int64(Date().timeIntervalSince1970 * 1_000) - ClusterDependencyFactRepository.maximumReadyAgeMilliseconds
            guard planningInputs.values.allSatisfy({ $0.fact.observedAtMilliseconds >= cutoff }),
                  dispatch.links.areCurrent(planningInputs.values.map(\.link)),
                  try plans.keys.allSatisfy({ try isEligible($0.nodeUUID) }) else {
                throw HostwrightDiagnostic(code: .daemonConflict, message: "Worker readiness or admission changed while sealing the rollout wave. Run the preview again.")
            }
        }
        let verified = wave.requiringWorkerPlans(plans)
        let targets = try verified.workers.flatMap(\.replicas).map { replica in
            let placement = replica.placement
            guard let input = planningInputs[placement], let assignment = entry.assignments[placement.nodeUUID],
                  let nodePlan = replica.workerPlanSHA256, let replacement = replica.replacementResourceUUID else {
                throw ClusterAssignmentStateError.invalidBinding
            }
            return ClusterRollingUpdateApproval.Target(
                placement: .init(serviceName: placement.serviceName, replicaIndex: placement.replicaIndex, nodeUUID: placement.nodeUUID, epoch: placement.epoch),
                assignment: assignment, serverSHA256: input.link.target.serverSHA256, workerPlanSHA256: nodePlan,
                previousResourceUUID: replica.observedResourceUUID, replacementResourceUUID: replacement
            )
        }
        let approval = targets.isEmpty ? nil : try ClusterRollingUpdateApproval(
            operation: entry, authority: authority, desiredManifestSHA256: manifestHash, subjectID: operatorFence.subject,
            operatorGeneration: operatorFence.generation, timeoutSeconds: options.timeoutSeconds, parallelism: options.parallelism, targets: targets,
            replacesExpiredApprovalSHA256: permits.latestAbandonedApproval(operation: entry, authority: authority, now: Date())
        )
        if let confirmation = options.confirmationPlanSHA256 {
            guard let approval, confirmation == (try approval.sha256()), let initiatingLink = planningInputs.values.first?.link else {
                throw HostwrightDiagnostic(code: .daemonConflict, message: "The rollout wave changed. Run the cluster update preview again.")
            }
            var activated: ClusterDisruptionPermitRepository.AuthorizedWave?
            let budget = Self.budget(from: sampled, entry: entry)
            let accepted = try dispatch.links.recordIfCurrent(initiatingLink, requiring: budget.links) {
                try authorize()
                activated = try permits.authorizeWave(approval: approval, confirmation: confirmation, desiredManifest: canonical,
                    operation: entry, authority: authority, observations: budget.observations, now: Date())
            }
            guard accepted, let activated else { throw Self.unsettledAssignment }
            return try await execute(activated, entry: entry, authority: authority, canonical: canonical,
                replicas: placement.replicas, deadline: deadline, authorize: authorize, output: options.output)
        }
        return try Report(projectUUID: project, baseOperationUUID: entry.operationUUID, baseClusterPlanSHA256: entry.planSHA256,
            desiredManifestSHA256: manifestHash, confirmationPlanSHA256: try approval?.sha256(), wave: verified).render(output: options.output)
    }

    private func execute(
        _ wave: ClusterDisruptionPermitRepository.AuthorizedWave, entry: ClusterInitialUpJournal.Entry, authority: ClusterWorkerRemovalAuthority,
        canonical: String, replicas: [ClusterReplicaPlacement], deadline: ContinuousClock.Instant,
        authorize: @escaping @Sendable () throws -> Void, output: CLIOutputFormat
    ) async throws -> CLIRunResult {
        let execution = DaemonClusterRollingUpdateDispatch(permits: .init(store: store), workers: dispatch)
        let result = try await execution.execute(wave, manifest: canonical, entry: entry, authority: authority, deadline: deadline, authorize: authorize) { deadline in
            let sampled = try await observations(for: replicas, entry: entry, authority: authority, deadline: deadline, authorize: authorize)
            return Self.budget(from: sampled, entry: entry)
        }
        let status = result.abandoned ? "expiredUnopened" : (result.pending.isEmpty ? "completed" : "held")
        let exit = status == "completed" ? CLIExitCode.success.rawValue : CLIExitCode.partialFailure.rawValue
        if output == .json {
            let payload = WaveResult(status: status, completedPlacementIDs: result.completed.sorted(by: { $0.uuidString < $1.uuidString }),
                                     pendingPlacementIDs: result.pending.sorted(by: { $0.uuidString < $1.uuidString }))
            return .init(standardOutput: String(decoding: try ControlPlaneCanonicalJSON.encode(payload), as: UTF8.self) + "\n", exitCode: exit)
        }
        if result.abandoned {
            return .init(standardOutput: "Cluster update approval expired before execution. Run the cluster update preview again.\n", exitCode: exit)
        }
        return .init(standardOutput: "Cluster update wave \(status). \(result.completed.count) completed, \(result.pending.count) pending.\n", exitCode: exit)
    }

    private struct WaveResult: Encodable {
        let kind = "cluster.update.wave-result"
        let status: String
        let completedPlacementIDs: [UUID]
        let pendingPlacementIDs: [UUID]
    }

    private static func budget(
        from sampled: [WorkerFacts], entry: ClusterInitialUpJournal.Entry
    ) -> DaemonClusterRollingUpdateDispatch.Budget {
        let now = Int64(Date().timeIntervalSince1970 * 1_000)
        let observations = sampled.flatMap { worker in
            worker.facts.compactMap { _, fact -> ClusterDisruptionObservation? in
                let received = worker.receivedAtMilliseconds
                guard let assignment = entry.assignments[fact.target.nodeUUID], fact.observedAtMilliseconds <= received,
                      fact.observedAtMilliseconds >= now - ClusterDependencyFactRepository.maximumReadyAgeMilliseconds,
                      fact.restartVerified == nil else { return nil }
                return .init(fact: fact, assignment: assignment, serverSHA256: worker.link.target.serverSHA256, receivedAtMilliseconds: received)
            }
        }
        let used = Set(observations.map { $0.fact.target.nodeUUID })
        return .init(observations: observations, links: sampled.map(\.link).filter { used.contains($0.target.nodeUUID) })
    }

    private struct WorkerFacts {
        let link: DaemonClusterControlLinks.Link
        let facts: [(ClusterReplicaPlacement, ClusterDependencyFact)]
        let receivedAtMilliseconds: Int64
    }

    private func isEligible(_ node: UUID) throws -> Bool {
        guard let record = try roster.load(nameOrUUID: node.uuidString) else { return false }
        return record.role == .worker && record.condition == "Ready" && record.capacityStatus == .current && !record.cordoned
    }

    private func observations(
        for replicas: [ClusterReplicaPlacement], entry: ClusterInitialUpJournal.Entry, authority: ClusterWorkerRemovalAuthority,
        deadline: ContinuousClock.Instant, authorize: () throws -> Void
    ) async throws -> [WorkerFacts] {
        let grouped = Dictionary(grouping: replicas, by: \.nodeUUID)
        var observations: [WorkerFacts] = []
        for node in grouped.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard let local = grouped[node], let binding = entry.assignments[node],
                  let link = try? dispatch.currentLink(node: node, authority: authority) else { continue }
            let targets = try local.map { replica in
                guard let id = UUID(uuidString: replica.placementID(projectUUID: entry.projectUUID)) else {
                    throw ClusterAssignmentStateError.invalidBinding
                }
                return try ClusterDependencyTarget(projectUUID: entry.projectUUID, nodeUUID: node, placementID: id,
                                                   placementEpoch: replica.epoch, assignmentGeneration: binding.generation)
            }
            var collected: [(ClusterReplicaPlacement, ClusterDependencyFact)] = []
            for offset in stride(from: 0, to: targets.count, by: 256) {
                try Task.checkCancellation()
                try authorize()
                let remaining = ContinuousClock.now.duration(to: deadline)
                guard remaining > .zero else { break }
                let end = min(offset + 256, targets.count)
                do {
                    let facts = try await dispatch.collectReadiness(.init(
                        targetNodeUUID: node, operationUUID: entry.operationUUID, binding: binding, targets: Array(targets[offset..<end])
                    ), on: link, timeout: min(remaining, .seconds(5)))
                    collected += zip(local[offset..<end], facts).map { ($0, $1) }
                } catch {
                    try Task.checkCancellation()
                    break
                }
            }
            observations.append(.init(link: link, facts: collected, receivedAtMilliseconds: Int64(Date().timeIntervalSince1970 * 1_000)))
        }
        return observations
    }

    private static var unsettledAssignment: HostwrightDiagnostic {
        .init(code: .daemonConflict, message: "Cluster update preview requires the current completed assignment with no unsettled disruption or teardown.")
    }

    private struct Report: Encodable {
        let kind = "cluster.update.wave-preview"
        let projectUUID: UUID
        let baseOperationUUID: UUID
        let baseClusterPlanSHA256: String
        let desiredManifestSHA256: String
        let confirmationPlanSHA256: String?
        let wave: ClusterRollingUpdatePlanner.Wave

        func render(output: CLIOutputFormat) throws -> CLIRunResult {
            let exit = wave.status == .blocked ? CLIExitCode.partialFailure.rawValue : CLIExitCode.success.rawValue
            if output == .json {
                return .init(standardOutput: String(decoding: try ControlPlaneCanonicalJSON.encode(self), as: UTF8.self) + "\n", exitCode: exit)
            }
            var lines = ["Cluster update preview for \(projectUUID.uuidString.lowercased())"]
            if wave.status == .unchanged { lines.append("The desired revisions match the current assignment.") }
            if let confirmationPlanSHA256 { lines.append("Confirm this wave with --confirm-plan \(confirmationPlanSHA256).") }
            for worker in wave.workers {
                for replica in worker.replicas {
                    lines.append("Eligible \(replica.placement.serviceName)[\(replica.placement.replicaIndex)] on \(worker.nodeUUID.uuidString.lowercased()).")
                }
            }
            for hold in wave.held {
                let name = "\(hold.placement.serviceName)[\(hold.placement.replicaIndex)]"
                if let available = hold.availableAfterDisruption, let minimum = hold.minimumAvailable {
                    lines.append("Held \(name) because \(available) replicas would remain ready and \(minimum) are required.")
                } else {
                    lines.append("Held \(name) because \(hold.reason.rawValue).")
                }
            }
            return .init(standardOutput: lines.joined(separator: "\n") + "\n", exitCode: exit)
        }
    }
}
