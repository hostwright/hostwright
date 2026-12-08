import Foundation
import HostwrightCluster
import HostwrightControlPlane
import HostwrightCore
import HostwrightManifest
import HostwrightReconciler
import HostwrightRuntime
import HostwrightState

package struct ClusterWorkerRollingUpdatePlanning: Sendable {
    package static func plan(
        _ request: ClusterWorkerRollingUpdatePlanRequest, authority: ClusterWorkerAssignmentAuthority,
        store: SQLiteStateStore, runtime: @Sendable (RuntimeProviderID) throws -> any RuntimeAdapter
    ) async throws -> ClusterWorkerRollingUpdatePlan {
        let journal = ClusterWorkerAssignmentJournal(store: store)
        return try await journal.withCurrent(request.binding, operationUUID: request.observation.clusterOperationUUID, authority: authority) { assignment in
            try await build(request, assignment: assignment, store: store, runtime: runtime) {
                try journal.requireCurrent(assignment, authority: authority)
            }.response
        }
    }

    package static func planOnControl(
        _ request: ClusterWorkerRollingUpdatePlanRequest, authority: ClusterWorkerRemovalAuthority,
        store: SQLiteStateStore, runtime: @Sendable (RuntimeProviderID) throws -> any RuntimeAdapter,
        authorize: @Sendable () throws -> Void
    ) async throws -> (response: ClusterWorkerRollingUpdatePlan, preparation: ClusterControlRolloutPreparation) {
        let journal = ClusterInitialUpJournal(store: store)
        return try await StateUpgradeService(store: store).withSerializedLifecycleMutation {
            try authorize()
            let assignment = try journal.requireControlRolloutPredecessor(
                binding: request.binding, observation: request.observation, authority: authority)
            let built = try await build(request, assignment: assignment, store: store, runtime: runtime) {
                try authorize()
                guard try journal.requireControlRolloutPredecessor(
                    binding: request.binding, observation: request.observation, authority: authority) == assignment else {
                    throw ClusterAssignmentStateError.staleAssignment
                }
            }
            let preparation = try ClusterControlRolloutPreparation(canonicalPlan: built.plan.canonicalJSON(),
                nativePredecessorUUID: built.nativeInstance, retainedUpGroup: built.group, owner: built.owner)
            return (built.response, preparation)
        }
    }

    package static func prepare(
        _ request: ClusterWorkerRollingUpdatePlanRequest,
        authorization: ClusterWorkerRolloutPreparation.Authorization, authority: ClusterWorkerAssignmentAuthority,
        store: SQLiteStateStore, runtime: @Sendable (RuntimeProviderID) throws -> any RuntimeAdapter,
        requireLiveSession: @Sendable () throws -> Void
    ) async throws -> ClusterWorkerRolloutPreparation {
        try authorization.validate()
        let dispatch = authorization.dispatch
        let fact = request.observation
        guard dispatch.permit.assignment == request.binding, fact == authorization.observation,
              lifecycleSHA256(Data(request.canonicalManifest.utf8)) == authorization.manifestSHA256 else {
            throw ClusterDisruptionPermitError.invalidObservation
        }
        try requireLiveSession()
        let journal = ClusterWorkerAssignmentJournal(store: store)
        let repository = ClusterWorkerRolloutPreparationRepository(store: store)
        return try await journal.withCurrent(request.binding, operationUUID: fact.clusterOperationUUID, authority: authority) { assignment in
            try requireLiveSession()
            if let saved = try repository.load(authorization, assignment: assignment, authority: authority, requireSession: requireLiveSession) {
                let plan = try JSONDecoder().decode(LifecyclePlan.self, from: Data(saved.canonicalPlan.utf8))
                guard plan.planSHA256 == authorization.planSHA256 else { throw ClusterAssignmentStateError.conflictingReplay }
                return saved
            }
            let built = try await build(request, assignment: assignment, store: store, runtime: runtime) {
                try journal.requireCurrent(assignment, authority: authority)
            }
            guard built.response.planSHA256 == authorization.planSHA256,
                  built.response.replacementResourceUUID == dispatch.replacementResourceUUID else {
                throw ClusterAssignmentStateError.staleAssignment
            }
            let prepared = try ClusterWorkerRolloutPreparation(authorization: authorization, canonicalPlan: built.plan.canonicalJSON(),
                retainedUpGroup: built.group, owner: built.owner, nativePredecessorUUID: built.nativeInstance)
            try repository.record(prepared, assignment: assignment, authority: authority, requireSession: requireLiveSession)
            return prepared
        }
    }

    private struct BuiltPlan {
        let plan: LifecyclePlan
        let group: OperationGroupRecord
        let owner: OwnershipRecord
        let nativeInstance: UUID
        let response: ClusterWorkerRollingUpdatePlan
    }

    private static func build(
        _ request: ClusterWorkerRollingUpdatePlanRequest, assignment: ClusterAcceptedAssignment,
        store: SQLiteStateStore, runtime: @Sendable (RuntimeProviderID) throws -> any RuntimeAdapter, requireCurrent: () throws -> Void
    ) async throws -> BuiltPlan {
        let fact = request.observation
        let target = fact.target
        let binding = request.binding
        try Task.checkCancellation()
        try requireFresh(fact)
        guard let previousResource = fact.resourceUUID, target.nodeUUID == assignment.nodeUUID,
              target.assignmentGeneration == binding.generation, target.projectUUID == binding.projectUUID,
              let group = try store.operationGroups.latest(groupIdempotencyKey: binding.nodePlanSHA256),
              group.operationID == assignment.clusterOperationUUID.uuidString.lowercased(), group.planHash == binding.nodePlanSHA256,
              group.groupKind == "lifecycle-v1", group.plannedActionType == "up", group.status == .succeeded,
              group.fencingToken == binding.fencingToken.uuidString.lowercased() else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        let prior = try LifecyclePersistedIntentCodec.decode(group.intentJSONRedacted)
        guard prior.command == .up, prior.planSHA256 == binding.nodePlanSHA256, prior.providerID == .appleContainerization,
              prior.clusterScope?.nodeUUID == assignment.nodeUUID, prior.clusterScope?.placementMapSHA256 == binding.placementMapSHA256,
              prior.clusterScope?.fencingToken == binding.fencingToken else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        let placement = try ClusterOwnershipPlacement(nodeUUID: target.nodeUUID, placementID: target.placementID, epoch: target.placementEpoch)
        let originals = prior.nodes.filter { $0.action == .create && $0.clusterPlacement == placement }
        guard originals.count == 1, let original = originals.first, original.resourceUUID == previousResource.uuidString.lowercased() else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        let previous = try LifecycleRevisionCodec.decodeRedactedDesiredJSON(original.desiredSpecificationJSONRedacted)
        let mapped = try desiredService(request.canonicalManifest, assignment: assignment, placement: placement, previous: previous)
        let owners = try store.ownership.clusterContainers(projectUUID: binding.projectUUID, nodeUUID: target.nodeUUID)
        let matches = owners.filter { $0.resourceIdentifier == original.resourceIdentifier || $0.resourceUUID == original.resourceUUID || $0.clusterPlacement == placement }
        guard matches.count == 1, let owner = matches.first, owner.clusterPlacement == placement,
              owner.resourceUUID == original.resourceUUID, owner.resourceIdentifier == original.resourceIdentifier,
              owner.resourceGeneration == original.resourceGeneration, owner.projectID == prior.projectID,
              owner.projectResourceUUID == prior.projectResourceUUID, owner.projectGeneration == prior.projectGeneration,
              owner.providerGeneration == prior.providerGeneration, owner.fencingToken == original.fencingToken,
              RuntimeProviderBinding.stableID(for: owner.runtimeAdapter) == prior.providerID,
              try OwnershipAuthorityMetadata.decode(from: owner.metadataJSONRedacted)?.deletionTimestamp == nil else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        let adapter = try runtime(prior.providerID)
        let capability = try await adapter.capabilitySnapshot()
        guard capability.descriptor.providerID == prior.providerID, capability.canonicalSHA256 == prior.capabilitySHA256 else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        if !mapped.probes.configuredKinds.isEmpty {
            guard ContainerizationHelperExecProbeRequest.isSupported(by: capability),
                  mapped.probes.configuredKinds.allSatisfy({ kind in
                      guard kind != .liveness, let probe = mapped.probes[kind], case .exec(let action) = probe.action else { return false }
                      return ContainerizationHelperExecProbeRequest.validCommand(action.command, timeoutSeconds: probe.timeoutSeconds)
                  }) else { throw ClusterAssignmentStateError.invalidBinding }
        }
        let inventory = try await adapter.inventory()
        let container = try runningContainer(owner: owner, identity: mapped.identity, project: binding.projectUUID,
                                             provider: prior.providerID, inventory: inventory)
        let evidence = try await adapter.localImageEvidence(for: mapped.image)
        guard evidence.operatingSystem == mapped.platformOperatingSystem, evidence.architecture == mapped.platformArchitecture else {
            throw RuntimeImageDigestLockError.evidenceMismatch
        }
        let lock = try RuntimeImageDigestLock.resolve(requestedReference: mapped.image, evidence: evidence, providerID: prior.providerID,
                                                      capabilitySHA256: prior.capabilitySHA256, nodeUUID: target.nodeUUID)
        let desired = LifecycleImageLockBinder.withLock(mapped, lock: lock)
        let revision = try LifecycleRevisionCodec.revisionSHA256(for: desired)
        let (generation, overflow) = owner.resourceGeneration.addingReportingOverflow(1)
        guard !overflow else { throw ClusterAssignmentStateError.invalidBinding }
        let candidateID = HostwrightResourceUUID.legacy(kind: "service-revision", identifier: "\(owner.resourceUUID):\(generation):\(revision)")
        let candidateName = RuntimeServiceIdentity(projectName: desired.identity.projectName, serviceName: desired.identity.serviceName,
            instanceName: "candidate-g\(generation)-\(revision.prefix(12))").managedResourceIdentifier
        guard let replacement = UUID(uuidString: candidateID), !owners.contains(where: { $0.resourceUUID == candidateID || $0.resourceIdentifier == candidateName }),
              !inventory.containers.contains(where: { $0.name == candidateName || $0.ownership?.resourceUUID == candidateID }) else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        let resources = LifecycleUpdateResourceIdentity(identity: desired.identity, currentResourceIdentifier: owner.resourceIdentifier,
            currentResourceUUID: owner.resourceUUID, currentGeneration: owner.resourceGeneration, candidateResourceIdentifier: candidateName,
            candidateResourceUUID: candidateID, candidateGeneration: generation)
        let rollout = try LifecycleUpdatePlanner().plan(previous: .init(projectName: prior.projectName, services: [previous]),
            desired: .init(projectName: prior.projectName, services: [desired]), resources: [desired.identity: resources],
            fencingToken: binding.fencingToken.uuidString.lowercased())
        guard rollout.servicePlans.count == 1, rollout.servicePlans.first?.mode == .rolling else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        let sealedNodes = try rollout.nodes.map { node in
            try LifecyclePlanNode(key: node.key, action: node.action, serviceName: node.serviceName, resourceIdentifier: node.resourceIdentifier,
                resourceUUID: node.resourceUUID, resourceGeneration: node.resourceGeneration, fencingToken: node.fencingToken,
                dependencies: node.dependencies, preconditions: node.preconditions, postconditions: node.postconditions,
                timeoutSeconds: node.timeoutSeconds, compensation: node.compensation, desiredSpecificationJSONRedacted: node.desiredSpecificationJSONRedacted,
                clusterPlacement: placement)
        }
        let seal = ObservationSeal(binding: binding, operationUUID: assignment.clusterOperationUUID, controlNodeUUID: assignment.controlNodeUUID,
                                   groupID: group.id, runtimeInstanceID: container.runtimeID)
        let plan = try LifecyclePlan(command: .update, projectID: prior.projectID, projectName: prior.projectName,
            projectResourceUUID: prior.projectResourceUUID, projectGeneration: prior.projectGeneration,
            providerID: prior.providerID, providerGeneration: prior.providerGeneration, manifestSHA256: lifecycleSHA256(Data(request.canonicalManifest.utf8)),
            observationSHA256: lifecycleSHA256(ControlPlaneCanonicalJSON.encode(seal)), capabilitySHA256: prior.capabilitySHA256,
            nodes: sealedNodes, clusterScope: .init(nodeUUID: target.nodeUUID, assignmentGeneration: binding.generation,
                placementMapSHA256: binding.placementMapSHA256, fencingToken: binding.fencingToken,
                operationUUID: assignment.clusterOperationUUID, remoteGates: []))
        try Task.checkCancellation()
        try requireFresh(fact)
        try requireCurrent()
        guard try store.operationGroups.load(id: group.id) == group,
              try store.ownership.clusterContainers(projectUUID: binding.projectUUID, nodeUUID: target.nodeUUID) == owners else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        guard let nativeInstance = UUID(uuidString: container.runtimeID) else { throw ClusterAssignmentStateError.invalidBinding }
        return .init(plan: plan, group: group, owner: owner, nativeInstance: nativeInstance,
            response: .init(planSHA256: plan.planSHA256, previousResourceUUID: previousResource, replacementResourceUUID: replacement))
    }

    private static func desiredService(
        _ canonical: String, assignment: ClusterAcceptedAssignment, placement: ClusterOwnershipPlacement, previous: DesiredRuntimeService
    ) throws -> DesiredRuntimeService {
        let current = try ManifestValidator.validated(assignment.inputs.canonicalManifest)
        let next = try ManifestValidator.validated(canonical)
        let map = try JSONDecoder().decode(ClusterPlacementMap.self, from: Data(assignment.inputs.canonicalPlacementMapJSON.utf8))
        guard try ManifestCanonicalEncoder.encode(next) == canonical, current.imageTrust == nil, current.imageSBOM == nil,
              current.imageVulnerability == nil, current.imageProvenance == nil, current.volumes.isEmpty, current.networks.isEmpty,
              current.certificates.isEmpty, current.ingress.isEmpty, current.tunnels.isEmpty,
              let index = current.services.firstIndex(where: { $0.name == previous.logicalServiceName }),
              let replacement = next.services.first(where: { $0.name == previous.logicalServiceName }), let image = replacement.image,
              current.services[index].image != image, current.services[index].update.strategy == .rolling,
              current.services[index].update.maxSurge == 0, current.services[index].update.maxUnavailable > 0 else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        let service = current.services[index]
        guard service.dependsOn.isEmpty, service.secretEnv.isEmpty, service.mounts.isEmpty, service.volumes.isEmpty,
              service.networks.isEmpty, service.hostAccess.isEmpty, service.publishedPorts.isEmpty, service.publishedSockets.isEmpty else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        var expected = current
        expected.services[index].image = image
        guard next == expected else { throw ClusterAssignmentStateError.invalidBinding }
        let slice = try ManifestRuntimeMapper.mapClusterSlice(next, placements: map, nodeUUID: assignment.nodeUUID,
                                                             controlNodeUUID: assignment.controlNodeUUID, schedulerAdmissionValidated: true)
        guard !slice.mapping.issues.contains(where: { $0.severity == .blocker }),
              try slice.ownershipPlacements()[previous.identity] == placement,
              let desired = slice.mapping.desiredState.services.first(where: { $0.identity == previous.identity }),
              service.health == nil else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        return desired
    }

    private static func runningContainer(
        owner: OwnershipRecord, identity: RuntimeServiceIdentity, project: UUID,
        provider: RuntimeProviderID, inventory: RuntimeInventory
    ) throws -> RuntimeInventoryContainer {
        let evidence = RuntimeInventoryOwnershipEvidence(resourceUUID: owner.resourceUUID, projectUUID: project.uuidString.lowercased(),
            resourceGeneration: owner.resourceGeneration, projectGeneration: owner.projectGeneration, providerID: provider,
            providerGeneration: owner.providerGeneration, fencingToken: owner.fencingToken)
        let matches = inventory.containers.filter { $0.name == owner.resourceIdentifier || $0.ownership?.resourceUUID == owner.resourceUUID }
        guard inventory.authority == .appleContainerizationRuntimeList, matches.count == 1, let container = matches.first,
              container.lifecycle == .running, container.name == owner.resourceIdentifier,
              container.ownership == evidence, UUID(uuidString: container.runtimeID) != nil,
              container.runtimeID != owner.resourceUUID else { throw ClusterAssignmentStateError.staleAssignment }
        let labels = Dictionary(container.labels.map { ($0.key, $0.value) }, uniquingKeysWith: { first, _ in first })
        guard labels.count == container.labels.count,
              RuntimeManagedResourceIdentity.labelsMatch(labels, identity: identity, resourceIdentifier: owner.resourceIdentifier) else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        return container
    }

    private static func requireFresh(_ fact: ClusterDependencyFact) throws {
        let now = Int64(Date().timeIntervalSince1970 * 1_000)
        guard fact.observedAtMilliseconds >= now - ClusterDependencyFactRepository.maximumReadyAgeMilliseconds,
              fact.observedAtMilliseconds <= now + ClusterDependencyFactRepository.maximumClockLeadMilliseconds else {
            throw ClusterDependencyFactError.staleObservation
        }
    }

    private struct ObservationSeal: Encodable {
        let domain = "hostwright-cluster-worker-rollout-plan-v1"
        let binding: ClusterAssignmentBinding
        let operationUUID: UUID
        let controlNodeUUID: UUID
        let groupID: String
        let runtimeInstanceID: String
    }
}
