import Foundation
import HostwrightCluster
import HostwrightControlPlane
import HostwrightDaemonCore
import HostwrightCore
import HostwrightManifest
import HostwrightReconciler
import HostwrightRuntime
import HostwrightState
import Synchronization

package struct ClusterWorkerExitedRestart: Sendable {
    private struct Replica {
        let desired: DesiredRuntimeService
        let owner: OwnershipRecord
        let native: RuntimeInventoryContainer
    }

    private struct RestartAuditPayload: Encodable {
        let binding: ClusterAssignmentBinding
        let resourceUUID: String
        let resourceGeneration: Int
        let fencingToken: String
        let expectedExitedInstance: RuntimeExitedInstance
    }

    private let store: SQLiteStateStore
    private let environment: CLIEnvironment
    private let journal: ClusterWorkerAssignmentJournal
    private let admission: ClusterWorkerRestartAdmission
    private let auditRecorder: (any ControlSecurityAuditRecording)?

    package init(store: SQLiteStateStore, environment: CLIEnvironment, auditRecorder: (any ControlSecurityAuditRecording)? = nil) {
        self.store = store
        self.environment = environment
        self.auditRecorder = auditRecorder
        journal = ClusterWorkerAssignmentJournal(store: store)
        admission = ClusterWorkerRestartAdmission(store: store)
    }

    package func reconcile(
        project: UUID, credential: ClusterWorkerMembershipRepository.Credential,
        requireOrdinaryMode: @escaping @Sendable () throws -> Void
    ) async throws -> Bool {
        guard try hostwrightStateStoreConfiguration(explicitPath: nil, environment: environment).databasePath == store.path else {
            throw ClusterAssignmentStateError.invalidAuthority
        }
        guard let assignment = try journal.current(project: project) else { return false }

        return try await journal.withPersistedCurrent(assignment) { current in
            try Task.checkCancellation()
            try requireOrdinaryMode()
            let lineage = try journal.restartLineage(for: current, credential: credential)
            guard let source = lineage.last,
                  let group = try store.operationGroups.latest(groupIdempotencyKey: source.binding.nodePlanSHA256),
                  group.status == .succeeded else { return false }
            guard group.groupKind == "lifecycle-v1", group.plannedActionType == LifecycleCommand.up.rawValue,
                  group.checkpoint == "verified", group.planHash == source.binding.nodePlanSHA256,
                  group.operationID == source.clusterOperationUUID.uuidString.lowercased(),
                  group.fencingToken == source.binding.fencingToken.uuidString.lowercased() else {
                throw ClusterAssignmentStateError.invalidAuthority
            }
            let plan = try LifecyclePersistedIntentCodec.decode(group.intentJSONRedacted)
            guard plan.providerID == .appleContainerization, plan.projectID == group.projectID,
                  !plan.nodes.contains(where: { $0.action == .promote || $0.action == .retire }) else { return false }
            let manifest = try ManifestValidator.validated(current.inputs.canonicalManifest)
            let placements = try ClusterSupersededStopPlan.placementMap(current.inputs, project: project)
            var retained = Set(placements.replicas.filter { $0.nodeUUID == current.nodeUUID })
            for predecessor in lineage.dropFirst() {
                let previous = try ClusterSupersededStopPlan.placementMap(predecessor.inputs, project: project)
                retained.formIntersection(previous.replicas)
            }
            let retainedIDs = Set(retained.map { $0.placementID(projectUUID: project) })
            guard let scope = plan.clusterScope, placements.projectUUID == project,
                  plan.projectResourceUUID == project.uuidString.lowercased(), plan.command == .up,
                  plan.planSHA256 == source.binding.nodePlanSHA256, plan.manifestSHA256 == source.binding.manifestSHA256,
                  scope.nodeUUID == source.nodeUUID, scope.operationUUID == source.clusterOperationUUID,
                  scope.assignmentGeneration == source.binding.generation, scope.fencingToken == source.binding.fencingToken,
                  scope.placementMapSHA256 == source.binding.placementMapSHA256 else {
                throw ClusterAssignmentStateError.invalidBinding
            }
            let slice = try ManifestRuntimeMapper.mapClusterSlice(
                manifest, placements: placements, nodeUUID: current.nodeUUID,
                controlNodeUUID: current.controlNodeUUID, schedulerAdmissionValidated: true
            )
            let steps = try store.operationGroupSteps.load(groupID: group.id).filter { $0.direction == .forward }
            let verified = Dictionary(grouping: steps, by: \.stepKey).compactMapValues(\.last)
            let starts = plan.nodes.filter { $0.action == .start && verified[$0.key]?.status == .succeeded }
            guard !starts.isEmpty else { return false }
            let runtime = try environment.runtimeAdapterForProvider(.appleContainerization)
            let capability = try await runtime.capabilitySnapshot()
            let inventory = try await runtime.inventory()
            guard capability.descriptor.providerID == .appleContainerization,
                  capability.canonicalSHA256 == plan.capabilitySHA256,
                  inventory.authority == .appleContainerizationRuntimeList else { return false }
            let owners = try store.ownership.clusterContainers(projectUUID: project, nodeUUID: current.nodeUUID)
            let ownershipPlacements = try slice.ownershipPlacements()
            let replicas = slice.mapping.desiredState.services.compactMap { desired -> Replica? in
                guard let placement = ownershipPlacements[desired.identity],
                      retainedIDs.contains(placement.placementID.uuidString.lowercased()) else { return nil }
                return Self.replica(desired: desired, placement: placement, plan: plan, owners: owners, inventory: inventory)
            }
            let definitions = Dictionary(uniqueKeysWithValues: manifest.services.map { ($0.name, $0) })
            let ordered = replicas.sorted { lhs, rhs in
                let left = definitions[lhs.desired.logicalServiceName]?.restart?.priority ?? 0
                let right = definitions[rhs.desired.logicalServiceName]?.restart?.priority ?? 0
                if left != right { return left > right }
                return (lhs.desired.logicalServiceName, lhs.desired.replicaIndex)
                    < (rhs.desired.logicalServiceName, rhs.desired.replicaIndex)
            }
            for replica in ordered {
                let service = replica.desired.logicalServiceName
                guard let definition = definitions[service], definition.secretEnv.isEmpty,
                      definition.mounts.isEmpty, definition.volumes.isEmpty, replica.desired.mounts.isEmpty,
                      !slice.completionServices.contains(service),
                      let exit = Self.eligibleExit(native: replica.native, policy: replica.desired.restartPolicy),
                      starts.contains(where: { Self.matches($0, replica: replica) }),
                      Self.dependenciesAreReady(for: replica, slice: slice, replicas: replicas) else { continue }
                let scope = ClusterWorkerRestartAdmission.Scope(
                    credential: credential, assignment: current, lineage: lineage, group: group, owner: replica.owner, exit: exit
                )
                guard try !admission.isPlacementHeld(scope) else { continue }
                let policy = RestartBudgetPolicy(service: definition.restart, project: manifest.restartBudget)
                if try await restart(
                    replica, using: runtime, scope: scope, assignment: current, plan: plan,
                    exit: exit, budget: policy, requireOrdinaryMode: requireOrdinaryMode
                ) { return true }
            }
            return false
        }
    }

    private func restart(
        _ replica: Replica, using runtime: any RuntimeAdapter, scope: ClusterWorkerRestartAdmission.Scope,
        assignment: ClusterAcceptedAssignment, plan: LifecyclePlan, exit: RuntimeExitedInstance, budget: RestartBudgetPolicy,
        requireOrdinaryMode: @escaping @Sendable () throws -> Void
    ) async throws -> Bool {
        let operation = scope.operationID
        try requireOrdinaryMode()
        let reserved = try admission.hasAttempt(operation)
        guard try reserved || reserveBudget(for: replica, scope: scope, projectID: plan.projectID, budget: budget)
        else { return false }
        try Task.checkCancellation()
        try requireOrdinaryMode()
        guard try admission.isClaimPending(scope) else { return false }
        guard let request = UUID(uuidString: operation) else { throw ClusterAssignmentStateError.invalidBinding }
        let audit = auditRecorder.map {
            ClusterExecutionWireAudit(recorder: $0, subject: assignment.nodeUUID.uuidString.lowercased(), side: .worker)
        }
        let owner = replica.owner
        let payload = RestartAuditPayload(binding: assignment.binding, resourceUUID: owner.resourceUUID,
            resourceGeneration: owner.resourceGeneration, fencingToken: owner.fencingToken, expectedExitedInstance: exit)
        let auditRequest = ClusterExecutionWireAudit.Request(scope: .assignment, operation: assignment.clusterOperationUUID,
            request: request, worker: assignment.nodeUUID, planSHA256: assignment.binding.nodePlanSHA256,
            command: "offline-restart", payload: try ControlPlaneCanonicalJSON.encode(payload))
        try await ClusterExecutionWireAudit.run(audit, request: auditRequest, beginning: "accepted") {
            try Task.checkCancellation()
            try requireOrdinaryMode()
            try await startAdmitted(replica, using: runtime, scope: scope, plan: plan, exit: exit,
                operation: operation, node: assignment.nodeUUID, requireOrdinaryMode: requireOrdinaryMode)
        } outcome: { _ in "restarted" }
        return true
    }

    private func startAdmitted(
        _ replica: Replica, using runtime: any RuntimeAdapter, scope: ClusterWorkerRestartAdmission.Scope,
        plan: LifecyclePlan, exit: RuntimeExitedInstance, operation: String, node: UUID,
        requireOrdinaryMode: @escaping @Sendable () throws -> Void
    ) async throws {
        let owner = replica.owner
        let context = RuntimeMutationContext(
            providerID: plan.providerID, capabilitySHA256: plan.capabilitySHA256, operationID: operation,
            resourceUUID: owner.resourceUUID, resourceGeneration: owner.resourceGeneration,
            projectResourceUUID: plan.projectResourceUUID, projectGeneration: owner.projectGeneration,
            providerGeneration: owner.providerGeneration, fencingToken: owner.fencingToken, clusterNodeUUID: node
        )
        let claimed = Mutex(false)
        do {
            try await RuntimeActivationAuthority.$validator.withValue({
                try Task.checkCancellation()
                try requireOrdinaryMode()
                // The helper client calls this after the adapter has refreshed exact ownership evidence.
                try claimed.withLock { alreadyClaimed in
                    if alreadyClaimed {
                        try admission.requireClaimed(scope)
                        return
                    }
                    guard try admission.claim(scope) else { throw ClusterAssignmentStateError.invalidAuthority }
                    alreadyClaimed = true
                }
            }) {
                _ = try await runtime.execute(
                    PlannedRuntimeAction(
                        kind: .start, identity: replica.desired.identity, resourceIdentifier: owner.resourceIdentifier,
                        isDestructive: false, expectedExitedInstance: exit, summary: "Restart the exact exited assigned replica."
                    ),
                    confirmation: RuntimeMutationConfirmation(
                        confirmed: true, reason: "Current persisted worker assignment restart",
                        planHash: plan.planSHA256, manifestHash: plan.manifestSHA256, context: context
                    )
                )
            }
        } catch {
            try Task.checkCancellation()
            guard claimed.withLock({ $0 }) else { throw error }
            let evidence = try? await runtime.inventory()
            try Task.checkCancellation()
            guard let expected = exit.restartSuccessorID(resourceUUID: owner.resourceUUID, operationID: operation),
                  let evidence, evidence.authority == .appleContainerizationRuntimeList,
                  let restarted = Self.replica(desired: replica.desired, placement: owner.clusterPlacement,
                                               plan: plan, owners: [owner], inventory: evidence),
                  restarted.native.runtimeID == expected, restarted.native.lifecycle == .running else {
                throw error
            }
        }
        try Task.checkCancellation()
        try requireOrdinaryMode()
        guard claimed.withLock({ $0 }) else { throw ClusterAssignmentStateError.invalidAuthority }
        try admission.requireClaimed(scope)
    }

    private func reserveBudget(
        for replica: Replica, scope: ClusterWorkerRestartAdmission.Scope, projectID: String, budget: RestartBudgetPolicy
    ) throws -> Bool {
        let service = replica.desired.logicalServiceName
        let formatter = ISO8601DateFormatter()
        let now = Date()
        let timestamp = formatter.string(from: now)
        let windowStart = formatter.string(from: now.addingTimeInterval(-TimeInterval(budget.projectWindowSeconds)))
        let count = try store.restartAttempts.admittedCount(projectID: projectID, since: windowStart)
        let previous = try store.restartPolicies.load(projectID: projectID, serviceName: service)
        let state = RestartPolicyEvaluator.preparedState(
            id: previous?.id ?? UUID().uuidString.lowercased(), projectID: projectID, serviceName: service,
            restartPolicy: replica.desired.restartPolicy, policy: budget, observedLifecycle: .exited, observedHealth: nil,
            previous: previous, projectCapacityAvailable: count < budget.projectMaxAttempts, timestamp: timestamp
        )
        guard state.status == .active, state.attemptCount < budget.maxAttempts else {
            if state.status != previous?.status, state.status == .crashLoopBlocked || state.status == .projectBudgetBlocked {
                try store.restartPolicies.recordTransition(
                    state: state,
                    history: RestartAttemptHistoryRecord(
                        id: UUID().uuidString.lowercased(), projectID: projectID, serviceName: service,
                        reasonClass: state.reasonClass, decision: state.status == .crashLoopBlocked ? .hold : .denied,
                        attemptNumber: state.attemptCount, projectAttemptNumber: count, admitted: false, holdToken: state.holdToken,
                        releaseGeneration: state.releaseGeneration, occurredAt: timestamp, policySHA256: state.policySHA256,
                        metadataJSONRedacted: state.metadataJSONRedacted
                    )
                )
            }
            return false
        }
        let attempt = RestartPolicyEvaluator.admittedAttempt(
            state: state, projectAttemptNumber: count + 1, operationID: scope.operationID, failed: false,
            reasonOverride: .processExit, timestamp: timestamp, historyID: scope.operationID
        )
        return try admission.reserve(scope, state: attempt.state, history: attempt.history, projectWindowStart: windowStart)
    }

    private static func matches(_ start: LifecyclePlanNode, replica: Replica) -> Bool {
        let owner = replica.owner
        return start.resourceUUID == owner.resourceUUID && start.resourceIdentifier == owner.resourceIdentifier
            && start.resourceGeneration == owner.resourceGeneration && start.fencingToken == owner.fencingToken
            && start.clusterPlacement == owner.clusterPlacement && start.serviceName == replica.desired.identity.displayName
    }

    private static func replica(
        desired: DesiredRuntimeService, placement: ClusterOwnershipPlacement?, plan: LifecyclePlan,
        owners: [OwnershipRecord], inventory: RuntimeInventory
    ) -> Replica? {
        guard let placement else { return nil }
        let matches = owners.filter { $0.clusterPlacement == placement && $0.serviceName == desired.logicalServiceName }
        guard matches.count == 1, let owner = matches.first, owner.projectID == plan.projectID,
              owner.projectResourceUUID == plan.projectResourceUUID, owner.projectGeneration == plan.projectGeneration,
              owner.providerGeneration == plan.providerGeneration, owner.fencingToken == plan.clusterScope?.fencingToken.uuidString.lowercased(),
              RuntimeProviderBinding.stableID(for: owner.runtimeAdapter) == .appleContainerization else { return nil }
        let candidates = inventory.containers.filter { $0.name == owner.resourceIdentifier || $0.ownership?.resourceUUID == owner.resourceUUID }
        let expected = RuntimeInventoryOwnershipEvidence(
            resourceUUID: owner.resourceUUID, projectUUID: plan.projectResourceUUID, resourceGeneration: owner.resourceGeneration,
            projectGeneration: owner.projectGeneration, providerID: plan.providerID,
            providerGeneration: owner.providerGeneration, fencingToken: owner.fencingToken
        )
        guard candidates.count == 1, let container = candidates.first, container.name == owner.resourceIdentifier,
              container.ownership == expected,
              RuntimeManagedResourceIdentity.labelsMatch(
                  Dictionary(uniqueKeysWithValues: container.labels.map { ($0.key, $0.value) }),
                  identity: desired.identity, resourceIdentifier: owner.resourceIdentifier
              ) else { return nil }
        return Replica(desired: desired, owner: owner, native: container)
    }

    static func eligibleExit(native: RuntimeInventoryContainer, policy: RuntimeRestartPolicy) -> RuntimeExitedInstance? {
        guard native.lifecycle == .exited, let exit = native.initExit,
              policy == .unlessStopped || (policy == .onFailure && exit.exitCode != 0) else { return nil }
        let proof = RuntimeExitedInstance(runtimeInstanceID: native.runtimeID, initExit: exit)
        return proof.isValid ? proof : nil
    }

    private static func dependenciesAreReady(for replica: Replica, slice: ClusterPlacementSlice, replicas: [Replica]) -> Bool {
        guard !slice.remoteDependencies.contains(where: { $0.dependent == replica.desired.identity }) else { return false }
        return replica.desired.dependencies.allSatisfy { dependency in
            let expected = slice.replicas.filter { $0.serviceName == dependency.serviceName }
            let observed = replicas.filter { $0.desired.logicalServiceName == dependency.serviceName }
            guard !expected.isEmpty, observed.count == expected.count else { return false }
            return observed.allSatisfy { prerequisite in
                switch dependency.condition {
                case .started: prerequisite.native.lifecycle == .running
                case .ready: prerequisite.native.lifecycle == .running && prerequisite.native.health.state == .healthy
                case .completed: prerequisite.native.lifecycle == .exited && prerequisite.native.initExit?.exitCode == 0
                }
            }
        }
    }
}
