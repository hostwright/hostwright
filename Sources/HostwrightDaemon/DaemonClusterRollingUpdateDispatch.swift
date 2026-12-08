import CryptoKit
import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightState

struct DaemonClusterRollingUpdateDispatch: Sendable {
    let permits: ClusterDisruptionPermitRepository
    let workers: DaemonClusterWorkerLifecycleDispatch
    let control: ClusterWorkerRolloutNativeExecution?

    struct Result: Equatable, Sendable {
        let completed: Set<UUID>
        let pending: Set<UUID>
        let abandoned: Bool
    }

    struct Budget: Sendable {
        let observations: [ClusterDisruptionObservation]
        let links: [DaemonClusterControlLinks.Link]
    }

    func execute(
        _ wave: ClusterDisruptionPermitRepository.AuthorizedWave, manifest: String, entry: ClusterInitialUpJournal.Entry,
        authority: ClusterWorkerRemovalAuthority, deadline: ContinuousClock.Instant,
        authorize: @escaping @Sendable () throws -> Void,
        measure: (ContinuousClock.Instant) async throws -> Budget
    ) async throws -> Result {
        try authorize()
        let approval = wave.approval
        guard approval.projectUUID == entry.projectUUID, approval.baseOperationUUID == entry.operationUUID,
              approval.baseClusterPlanSHA256 == entry.planSHA256,
              SHA256.hash(data: Data(manifest.utf8)).map({ String(format: "%02x", $0) }).joined() == approval.desiredManifestSHA256,
              try permits.authorizedWave(approval.sha256(), operation: entry, authority: authority, now: Date()) == wave else {
            throw ClusterDisruptionPermitError.invalidScope
        }
        let unsettled = try permits.unsettled(operation: entry, authority: authority, now: Date())
        let pending = Set(wave.dispatches.filter { unsettled.contains(.dispatched($0)) }.map { $0.permit.target.placementID })
        var completed = Set(wave.dispatches.map { $0.permit.target.placementID }).subtracting(pending)
        if completed.isEmpty, Self.isExpired(wave), try await abandonExpiredWave(
            wave, entry: entry, authority: authority, deadline: deadline, authorize: authorize
        ) {
            return .init(completed: [], pending: [], abandoned: true)
        }
        for activation in wave.targets where pending.contains(activation.dispatch.permit.target.placementID) {
            try Task.checkCancellation()
            try authorize()
            let dispatch = activation.dispatch
            let node = dispatch.permit.target.nodeUUID
            if node == authority.controlNodeUUID {
                guard let control, ContinuousClock.now < deadline else { break }
                let budget = try await measure(deadline)
                let fence: @Sendable () throws -> Void = {
                    try authorize()
                    guard workers.links.areCurrent(budget.links) else { throw ClusterDisruptionPermitError.invalidObservation }
                }
                let stopped = try await control.stopOnControl(wave: wave, dispatch: dispatch, operation: entry, authority: authority,
                                                              budget: budget.observations, authorize: fence)
                guard stopped == .stopped, ContinuousClock.now < deadline,
                      case .running = try await control.startCandidateOnControl(wave: wave, dispatch: dispatch, operation: entry,
                        authority: authority, authorize: authorize),
                      ContinuousClock.now < deadline,
                      try await control.retireOnControl(wave: wave, dispatch: dispatch, operation: entry,
                        authority: authority, authorize: authorize) != nil else { break }
                completed.insert(dispatch.permit.target.placementID)
                continue
            }
            let authorization = try ClusterWorkerRolloutPreparation.Authorization(wave: wave, dispatch: dispatch)
            guard let link = try? workers.currentLink(node: node, authority: authority),
                  link.target.serverSHA256 == authorization.serverSHA256 else { break }
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { break }
            let plan = try ClusterWorkerRollingUpdatePlanRequest(binding: dispatch.permit.assignment,
                observation: activation.observation, canonicalManifest: manifest)
            let requireWorker: @Sendable () throws -> Void = {
                try Task.checkCancellation()
                try authorize()
                guard try workers.currentLink(node: node, authority: authority).id == link.id else {
                    throw DaemonClusterWorkerLifecycleDispatch.DispatchError.workerUnavailable(node)
                }
                try permits.requireUnsettledDispatch(dispatch, operation: entry, authority: authority, now: Date())
            }

            do {
                _ = try await link.session.prepareRollingUpdate(
                    .init(plan: plan, authorization: authorization), timeout: min(remaining, .seconds(7)),
                    recorder: workers.auditRecorder, subject: approval.subjectID, authorize: requireWorker
                )
                let budget = try await measure(deadline)
                let participantLeaves = Dictionary(grouping: budget.links, by: { $0.target.nodeUUID })
                guard budget.observations.allSatisfy({ observation in
                    let node = observation.fact.target.nodeUUID
                    if node == authority.controlNodeUUID { return observation.serverSHA256 == nil }
                    let sources = participantLeaves[node, default: []]
                    return sources.count == 1 && sources.first?.target.serverSHA256 == observation.serverSHA256
                }) else { break }
                let requireDisruption: @Sendable () throws -> Void = {
                    try requireWorker()
                    guard workers.links.areCurrent(budget.links) else { throw ClusterDisruptionPermitError.invalidObservation }
                    try permits.requireDispatchBudget(dispatch, operation: entry, authority: authority,
                        observations: budget.observations, now: Date())
                }
                let executionTime = ContinuousClock.now.duration(to: deadline)
                guard executionTime > .zero else { break }
                let intent: ClusterWorkerRollingUpdateExecuteRequest.Intent? = Self.isExpired(wave) ? .resumeOpened : nil
                let response = try await link.session.executeRollingUpdate(
                    .init(authorization, intent: intent), timeout: executionTime, recorder: workers.auditRecorder, subject: approval.subjectID,
                    authorizeReply: requireWorker
                ) {
                    try requireDisruption()
                    if intent == nil, Self.isExpired(wave) { throw ClusterDisruptionPermitError.stalePermit }
                }
                guard response.status == .completed, let proof = response.completion else { break }
                let observedAt = Date()
                let received = Int64(observedAt.timeIntervalSince1970 * 1_000)
                let completedOnCurrentLink = try workers.links.recordIfCurrent(link, requiring: [link]) {
                    try authorize()
                    try permits.complete(.init(dispatch: dispatch, retiredResourceUUID: proof.retirement.predecessorResourceUUID,
                        replacement: .init(fact: proof.fact, assignment: dispatch.permit.assignment,
                            serverSHA256: link.target.serverSHA256, receivedAtMilliseconds: received)),
                        operation: entry, authority: authority, now: observedAt)
                }
                guard completedOnCurrentLink else { break }
                completed.insert(dispatch.permit.target.placementID)
            } catch {
                try Task.checkCancellation()
                try authorize()
                break
            }
        }
        return .init(completed: completed, pending: pending.subtracting(completed), abandoned: false)
    }

    private static func isExpired(_ wave: ClusterDisruptionPermitRepository.AuthorizedWave) -> Bool {
        Date().timeIntervalSince1970 * 1_000 >= Double(wave.expiresAtMilliseconds)
    }

    private func abandonExpiredWave(
        _ wave: ClusterDisruptionPermitRepository.AuthorizedWave, entry: ClusterInitialUpJournal.Entry, authority: ClusterWorkerRemovalAuthority,
        deadline: ContinuousClock.Instant, authorize: @escaping @Sendable () throws -> Void
    ) async throws -> Bool {
        var participants: [DaemonClusterControlLinks.Link] = []
        var proofs: [UUID: ClusterWorkerRolloutPreparationRepository.UnopenedExpiry] = [:]
        for dispatch in wave.dispatches {
            let permit = dispatch.permit
            let node = permit.target.nodeUUID
            if node == authority.controlNodeUUID {
                try authorize()
                guard try permits.claimControlStop(wave: wave, dispatch: dispatch, operation: entry, authority: authority,
                    now: Date()) == .expiredUnopened else { return false }
                continue
            }
            let authorization = try ClusterWorkerRolloutPreparation.Authorization(wave: wave, dispatch: dispatch)
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero, let link = try? workers.currentLink(node: node, authority: authority),
                  link.target.serverSHA256 == authorization.serverSHA256 else { return false }
            let requireWorker: @Sendable () throws -> Void = {
                try Task.checkCancellation()
                try authorize()
                guard try workers.currentLink(node: node, authority: authority).id == link.id else {
                    throw DaemonClusterWorkerLifecycleDispatch.DispatchError.workerUnavailable(node)
                }
                try permits.requireUnsettledDispatch(dispatch, operation: entry, authority: authority, now: Date())
            }
            do {
                let reply = try await link.session.executeRollingUpdate(
                    .init(authorization, intent: .verifyUnopenedExpiry), timeout: min(remaining, .seconds(7)),
                    recorder: workers.auditRecorder, subject: wave.approval.subjectID,
                    authorizeReply: requireWorker, authorize: requireWorker
                )
                guard let proof = reply.unopenedExpiry else { return false }
                proofs[permit.id] = proof
                participants.append(link)
            } catch {
                try Task.checkCancellation()
                try authorize()
                return false
            }
        }
        let abandon = {
            try authorize()
            try permits.abandonExpiredWave(wave, proofs: proofs, operation: entry, authority: authority, now: Date())
        }
        if let first = participants.first {
            return try workers.links.recordIfCurrent(first, requiring: participants, abandon)
        }
        try abandon()
        return true
    }
}
