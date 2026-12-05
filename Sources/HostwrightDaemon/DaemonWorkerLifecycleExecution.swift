import CryptoKit
import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightControlPlane
import HostwrightReconciler
import HostwrightState

struct DaemonWorkerLifecycleExecution: Sendable {
    let store: SQLiteStateStore
    let environment: CLIEnvironment
    let readiness: ClusterAssignedLiveReadiness

    init(store: SQLiteStateStore, environment: CLIEnvironment) {
        self.store = store
        self.environment = environment
        readiness = ClusterAssignedLiveReadiness(store: store)
    }

    func execute(
        _ request: ClusterWorkerPlanSliceRequest, confirmation: String, options: LifecycleCLIOptions,
        authority: ClusterWorkerAssignmentAuthority, requireLiveSession: @escaping @Sendable () throws -> Void
    ) async throws -> ClusterWorkerExecuteSliceResult {
        let lifecycle = try planner(target: request.targetNodeUUID, confirmation: confirmation)
        let result = if let offer = request.offer {
            try await lifecycle.executeOffer(
                options: options, offer: offer, operationUUID: request.operationUUID,
                assignmentGenerations: request.assignmentGenerations, authority: authority, requireLiveSession: requireLiveSession
            )
        } else if let binding = request.binding {
            try await lifecycle.executeAccepted(
                options: options, binding: binding, operationUUID: request.operationUUID,
                assignmentGenerations: request.assignmentGenerations, authority: authority, requireLiveSession: requireLiveSession
            )
        } else {
            throw ClusterAssignmentStateError.invalidBinding
        }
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
            status: status, operationUUID: request.operationUUID, nodePlanSHA256: result.planSHA256, waitingPlacementID: waitingPlacementID
        )
    }

    func runRecovery(removal: ClusterWorkerRemovalHandler, rotation: ClusterWorkerCertificateRotation) async {
        var lastCredential: ClusterWorkerMembershipRepository.Credential?
        let membership = ClusterWorkerMembershipRepository(store: store)
        await DaemonClusterRecoveryLoop.run { cursor in
            let credential = try membership.workerCredential()
            let after = lastCredential == credential ? cursor : nil
            lastCredential = credential
            return try await recover(after: after, credential: credential) {
                guard !removal.isAcknowledging, try !rotation.isAwaitingProof(credential: credential) else {
                    throw ClusterAssignmentStateError.invalidAuthority
                }
            }
        }
    }

    func recover(
        after cursor: UUID?, credential: ClusterWorkerMembershipRepository.Credential,
        requireOrdinaryMode: @escaping @Sendable () throws -> Void
    ) async throws -> UUID? {
        try requireOrdinaryMode()
        let journal = ClusterWorkerAssignmentJournal(store: store)
        let projects = try journal.currentProjects(after: cursor)
        for project in projects {
            try Task.checkCancellation()
            try requireOrdinaryMode()
            do {
                guard let assignment = try journal.current(project: project) else { continue }
                let lifecycle = try planner(target: credential.nodeUUID, confirmation: assignment.binding.nodePlanSHA256)
                if try await lifecycle.resumePersistedUp(
                    accepted: assignment, credential: credential, requireOrdinaryMode: requireOrdinaryMode
                ) != nil { return project }
            } catch {
                try Task.checkCancellation()
                try requireOrdinaryMode()
            }
        }
        return projects.count == ClusterWorkerAssignmentJournal.maximumProjectPageSize ? projects.last : nil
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
                let now = Date()
                let report = try sampler.measure(nodeID: target, now: now)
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
