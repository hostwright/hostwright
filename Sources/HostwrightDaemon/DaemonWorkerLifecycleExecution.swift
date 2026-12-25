import CryptoKit
import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightControlPlane
import HostwrightHealth
import HostwrightReconciler
import HostwrightState

struct DaemonWorkerLifecycleExecution: Sendable {
    let store: SQLiteStateStore
    let environment: CLIEnvironment
    let readiness: ClusterAssignedLiveReadiness

    private let pressureProbe: any HostPressureProbe

    init(store: SQLiteStateStore, environment: CLIEnvironment,
         pressureProbe: any HostPressureProbe = SchedulerMacOSHostPressureProbe()) {
        self.pressureProbe = pressureProbe
        self.store = store
        self.environment = environment
        readiness = ClusterAssignedLiveReadiness(store: store)
    }

    func stageSecrets(
        _ request: ClusterWorkerPlanSliceRequest, confirmation: String, options: LifecycleCLIOptions,
        authority: ClusterWorkerAssignmentAuthority, requireLiveSession: @escaping @Sendable () throws -> Void
    ) throws -> ClusterWorkerSecretStageReceipt {
        guard request.command == .up, let offer = request.offer else { throw ClusterAssignmentStateError.invalidBinding }
        return try planner(target: request.targetNodeUUID, confirmation: confirmation).stageSecrets(
            options: options, offer: offer, operationUUID: request.operationUUID, assignmentGenerations: request.assignmentGenerations,
            authority: authority, imageTrust: request.imageTrust, endpointSlice: request.endpointSlice,
            requireLiveSession: requireLiveSession
        )
    }

    func execute(
        _ request: ClusterWorkerPlanSliceRequest, confirmation: String, options: LifecycleCLIOptions,
        authority: ClusterWorkerAssignmentAuthority, requireLiveSession: @escaping @Sendable () throws -> Void
    ) async throws -> ClusterWorkerExecuteSliceResult {
        let result: LifecycleSagaExecutionResult
        if let stop = request.supersededStop, let offer = request.offer {
            result = try await ClusterWorkerSupersededStop(store: store, environment: environment).execute(
                offer, operation: request.operationUUID, predecessor: stop.predecessor, previousOperation: stop.previousOperationUUID,
                timeoutSeconds: request.timeoutSeconds, confirmation: confirmation, authority: authority,
                retainsLocalPlacements: stop.retainsLocalPlacements == true, retiresLocalPlacements: stop.retiresLocalPlacements == true,
                requireLiveSession: requireLiveSession
            )
        } else {
            result = try await executeOrdinary(request, options: options, confirmation: confirmation,
                                               authority: authority, requireLiveSession: requireLiveSession)
        }
        return try Self.sliceResult(result, operation: request.operationUUID, store: store)
    }

    static func sliceResult(_ result: LifecycleSagaExecutionResult, operation: UUID, store: SQLiteStateStore) throws -> ClusterWorkerExecuteSliceResult {
        let status: ClusterWorkerExecuteSliceResult.Status = switch result.status {
        case .succeeded: .succeeded
        case .alreadySucceeded: .alreadySucceeded
        case .compensated: .compensated
        case .interrupted: .interrupted
        case .safeHold: .safeHold
        }
        let waitSuffix = ":remote-dependency-wait"
        var waitingPlacementID: UUID?
        if status == .interrupted, result.checkpoint.hasSuffix(waitSuffix) {
            guard let group = try store.operationGroups.load(id: result.groupID), group.planHash == result.planSHA256 else {
                throw ClusterAssignmentStateError.invalidBinding
            }
            let intent = try LifecyclePersistedIntentCodec.decode(group.intentJSONRedacted)
            let blockedKey = result.checkpoint.dropLast(waitSuffix.count)
            guard let placement = intent.nodes.first(where: { $0.key == blockedKey })?.clusterPlacement,
                  intent.clusterScope?.remoteGates.contains(where: { $0.waitingPlacementID == placement.placementID }) == true else {
                throw ClusterAssignmentStateError.invalidBinding
            }
            waitingPlacementID = placement.placementID
        }
        return ClusterWorkerExecuteSliceResult(
            status: status, operationUUID: operation, nodePlanSHA256: result.planSHA256, waitingPlacementID: waitingPlacementID
        )
    }

    func executeRollingUpdate(
        _ request: ClusterWorkerRollingUpdateExecuteRequest, authority: ClusterWorkerAssignmentAuthority,
        requireLiveSession: @escaping @Sendable () throws -> Void
    ) async throws -> ClusterWorkerRollingUpdateExecuteResult {
        let authorization = request.authorization
        let dispatch = authorization.dispatch
        let permit = dispatch.permit
        let journal = ClusterWorkerAssignmentJournal(store: store)
        try requireLiveSession()
        guard let assignment = try journal.current(project: permit.assignment.projectUUID), assignment.binding == permit.assignment,
              assignment.clusterOperationUUID == permit.operationUUID else { throw ClusterAssignmentStateError.staleAssignment }
        let repository = ClusterWorkerRolloutPreparationRepository(store: store)
        if let expiry = try repository.expiredUnopened(authorization, assignment: assignment, authority: authority,
                                                        now: Date(), requireSession: requireLiveSession) {
            return .init(status: .expiredUnopened, unopenedExpiry: expiry)
        }
        if request.intent == .verifyUnopenedExpiry { return .init(status: .held) }
        if request.intent == .resumeOpened,
           try !repository.wasOpened(authorization, assignment: assignment, authority: authority, requireSession: requireLiveSession) {
            return .init(status: .held)
        }
        let native = ClusterWorkerRolloutNativeExecution(store: store, environment: environment)
        if try repository.promotedCandidate(for: permit.target, assignment: assignment, authority: authority) == nil {
            switch try await native.stop(authorization, authority: authority, requireLiveSession: requireLiveSession) {
            case .expiredUnopened:
                guard let expiry = try repository.expiredUnopened(authorization, assignment: assignment, authority: authority,
                                                                   now: Date(), requireSession: requireLiveSession) else { return .init(status: .held) }
                return .init(status: .expiredUnopened, unopenedExpiry: expiry)
            case .held: return .init(status: .held)
            case .stopped: break
            }
            guard case .running = try await native.startCandidate(authorization, authority: authority, requireLiveSession: requireLiveSession) else {
                return .init(status: .held)
            }
        }
        guard let retirement = try await native.retirePredecessor(authorization, authority: authority, requireLiveSession: requireLiveSession) else {
            return .init(status: .held)
        }
        let collector = ClusterAssignedReadinessCollection(store: store, runtime: environment.runtimeAdapterForProvider,
            probe: { try await readiness.sample($0) })
        guard let fact = try await collector.collect([permit.target], binding: permit.assignment,
            operationUUID: permit.operationUUID, authority: authority).first, dispatch.matchesReadyReplacement(fact),
            fact.observedAtMilliseconds >= retirement.retiredAtMilliseconds else { return .init(status: .held) }
        try requireLiveSession()
        return .init(status: .completed, completion: .init(retirement: retirement, fact: fact))
    }

    private func executeOrdinary(
        _ request: ClusterWorkerPlanSliceRequest, options: LifecycleCLIOptions, confirmation: String,
        authority: ClusterWorkerAssignmentAuthority, requireLiveSession: @escaping @Sendable () throws -> Void
    ) async throws -> LifecycleSagaExecutionResult {
        let lifecycle = try planner(target: request.targetNodeUUID, confirmation: confirmation)
        return if let start = request.start, let offer = request.offer {
            try await lifecycle.executeStart(options: options, offer: offer, operationUUID: request.operationUUID,
                assignmentGenerations: request.assignmentGenerations, start: start, authority: authority,
                imageTrust: request.imageTrust, requireLiveSession: requireLiveSession)
        } else if let removal = request.removal, let offer = request.offer {
            try await lifecycle.executeRemoval(
                options: options, offer: offer, operationUUID: request.operationUUID, assignmentGenerations: request.assignmentGenerations,
                down: removal.predecessor, downOperation: removal.previousOperationUUID, authority: authority, cleanup: removal.cleanup == true,
                requireLiveSession: requireLiveSession
            )
        } else if let down = request.down, let wave = down.wave, let offer = request.offer {
            try await lifecycle.executeDownOffer(
                options: options, offer: offer, operationUUID: request.operationUUID, assignmentGenerations: request.assignmentGenerations,
                previousOperation: down.previousOperationUUID, scheduleSHA256: down.scheduleSHA256,
                wave: .init(predecessor: down.predecessor, index: wave), authority: authority, requireLiveSession: requireLiveSession
            )
        } else if let offer = request.offer, request.down == nil {
            try await lifecycle.executeOffer(
                options: options, offer: offer, operationUUID: request.operationUUID,
                assignmentGenerations: request.assignmentGenerations, authority: authority,
                imageTrust: request.imageTrust, endpointSlice: request.endpointSlice, requireLiveSession: requireLiveSession
            )
        } else if let binding = request.binding {
            try await lifecycle.executeAccepted(
                options: options, binding: binding, operationUUID: request.operationUUID,
                assignmentGenerations: request.assignmentGenerations, authority: authority, requireLiveSession: requireLiveSession
            )
        } else {
            throw ClusterAssignmentStateError.invalidBinding
        }
    }

    func runRecovery(
        removal: ClusterWorkerRemovalHandler, rotation: ClusterWorkerCertificateRotation, auditRecorder: any ControlSecurityAuditRecording
    ) async {
        var lastCredential: ClusterWorkerMembershipRepository.Credential?
        let membership = ClusterWorkerMembershipRepository(store: store)
        await DaemonClusterRecoveryLoop.run { cursor in
            let credential = try membership.workerCredential()
            let after = lastCredential == credential ? cursor : nil
            lastCredential = credential
            return try await ClusterWorkerLifecyclePlanning.resumePersistedProjects(
                store: store, after: after, credential: credential, requireOrdinaryMode: {
                    guard !removal.isAcknowledging, try !rotation.isAwaitingProof(credential: credential) else {
                        throw ClusterAssignmentStateError.invalidAuthority
                    }
                }, auditRecorder: auditRecorder
            ) { confirmation in
                try planner(target: credential.nodeUUID, confirmation: confirmation)
            }
        }
    }

    private func planner(target: UUID, confirmation: String) throws -> ClusterWorkerLifecyclePlanning {
        let owner = try ownerSubjectID()
        let sampler = ClusterControlCapacitySampler(store: store)
        var worker = environment
        worker.lifecycleScheduler = LifecycleSchedulerContext(
            subjectID: owner,
            authorize: { plan in
                guard plan.planSHA256 == confirmation, plan.clusterScope?.nodeUUID == target else {
                    throw ClusterAssignmentStateError.invalidAuthority
                }
            },
            refresh: {
                let report = try ClusterControlCapacitySampler.sampleWorker(store: store) {
                    let now = Date()
                    let pressure = SchedulerPressureAuthorityCoordinator(
                        probe: pressureProbe, repository: store.schedulerAdmissions, clock: { now }
                    )
                    return try sampler.measure(nodeID: target, now: now, pressure: pressure)
                }
                let profiles = try ControlPlaneCanonicalJSON.encode(store.workloadProfiles.listProfiles())
                let profileDigest = SHA256.hash(data: profiles).map { String(format: "%02x", $0) }.joined()
                return LifecycleSchedulerHostSnapshot(
                    capacity: report.capacity, pressure: report.pressure, configDigest: confirmation,
                    profileDigest: profileDigest, labels: ["hostwright.io/architecture": "arm64"], observedAt: Date()
                )
            }
        )
        return ClusterWorkerLifecyclePlanning(environment: worker)
    }

    private func ownerSubjectID() throws -> String {
        let now = Date()
        let owners = Set(try store.rbac.listBindings().filter { $0.roleID == "owner" && $0.scope.kind == .global }.map(\.subjectID))
        let active = try owners.filter { owner in
            guard let identity = try store.controlIdentities.loadIdentity(owner), identity.revokedAt == nil else { return false }
            guard let expiresAt = identity.credentialExpiresAt else { return true }
            return ISO8601DateFormatter().date(from: expiresAt).map { $0 > now } ?? false
        }
        guard active.count == 1, let owner = active.first else { throw ClusterAssignmentStateError.invalidAuthority }
        return owner
    }
}
