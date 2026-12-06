import Foundation
import HostwrightManifest
import HostwrightRuntime
import HostwrightState

package struct ClusterAssignedReadinessProbeContext: Sendable {
    package let groupID: String
    package let owner: OwnershipRecord
    package let desired: DesiredRuntimeService
    package let native: RuntimeInventoryContainer
    package let capability: RuntimeCapabilitySnapshot

    package init(
        groupID: String, owner: OwnershipRecord, desired: DesiredRuntimeService,
        native: RuntimeInventoryContainer, capability: RuntimeCapabilitySnapshot
    ) {
        self.groupID = groupID
        self.owner = owner
        self.desired = desired
        self.native = native
        self.capability = capability
    }
}

package struct ClusterAssignedReadinessCollection: Sendable {
    private let store: SQLiteStateStore
    private let runtime: @Sendable (RuntimeProviderID) throws -> any RuntimeAdapter
    private let probe: @Sendable (ClusterAssignedReadinessProbeContext) async throws -> Bool

    package init(
        store: SQLiteStateStore, runtime: @escaping @Sendable (RuntimeProviderID) throws -> any RuntimeAdapter,
        probe: @escaping @Sendable (ClusterAssignedReadinessProbeContext) async throws -> Bool = { _ in false }
    ) {
        self.store = store
        self.runtime = runtime
        self.probe = probe
    }

    package func collect(
        _ targets: [ClusterDependencyTarget], binding: ClusterAssignmentBinding,
        operationUUID: UUID, authority: ClusterWorkerAssignmentAuthority
    ) async throws -> [ClusterDependencyFact] {
        let journal = ClusterWorkerAssignmentJournal(store: store)
        return try await journal.withCurrent(
            binding, operationUUID: operationUUID, authority: authority
        ) { assignment in
            guard let group = try store.operationGroups.latest(groupIdempotencyKey: binding.nodePlanSHA256),
                  [.active, .interrupted, .succeeded].contains(group.status),
                  group.operationID == operationUUID.uuidString.lowercased(),
                  group.planHash == binding.nodePlanSHA256,
                  group.fencingToken == binding.fencingToken.uuidString.lowercased() else {
                throw ClusterAssignmentStateError.staleAssignment
            }
            let currentPlan = try LifecyclePersistedIntentCodec.decode(group.intentJSONRedacted)
            let accepted = try ClusterAssignedLifecycleAuthority(
                assignment: assignment, session: authority, store: store, plan: currentPlan
            )
            let retained = try retainedReadinessEvidence(currentPlan: currentPlan, group: group, assignment: assignment,
                journal: journal, authority: authority)
            let plan = retained?.plan ?? currentPlan
            let evidenceGroup = retained?.group ?? group
            let placements = try JSONDecoder().decode(
                ClusterPlacementMap.self, from: Data(assignment.inputs.canonicalPlacementMapJSON.utf8)
            )
            let localPlacements = Dictionary(grouping: placements.replicas.filter { $0.nodeUUID == assignment.nodeUUID }) {
                $0.placementID(projectUUID: binding.projectUUID)
            }
            let manifest = try ManifestValidator.validated(assignment.inputs.canonicalManifest)
            let services = Dictionary(grouping: manifest.services, by: \.name)
            let serviceForTarget = try targets.map { target in
                guard target.projectUUID == binding.projectUUID, target.nodeUUID == assignment.nodeUUID,
                      target.assignmentGeneration == binding.generation,
                      let placements = localPlacements[target.placementID.uuidString.lowercased()],
                      placements.count == 1, let placement = placements.first, placement.epoch == target.placementEpoch,
                      let definitions = services[placement.serviceName], definitions.count == 1, let service = definitions.first else {
                    throw ClusterDependencyFactError.unauthorizedSource
                }
                return service
            }
            let desiredByPlacement: [UUID: DesiredRuntimeService]
            if serviceForTarget.contains(where: { $0.probes.startup != nil || $0.probes.readiness != nil }) {
                let slice = try ManifestRuntimeMapper.mapClusterSlice(
                    manifest, placements: placements, nodeUUID: assignment.nodeUUID, controlNodeUUID: assignment.controlNodeUUID,
                    schedulerAdmissionValidated: true
                )
                let ownership = try slice.ownershipPlacements()
                desiredByPlacement = Dictionary(uniqueKeysWithValues: slice.mapping.desiredState.services.compactMap { desired in
                    ownership[desired.identity].map { ($0.placementID, desired) }
                })
            } else {
                desiredByPlacement = [:]
            }
            let owners = try store.ownership.clusterContainers(projectUUID: binding.projectUUID, nodeUUID: assignment.nodeUUID)
            let newRevisions = Dictionary(grouping: plan.nodes.filter { $0.action == .create }, by: { $0.clusterPlacement?.placementID })
            let completionStarts = Dictionary(grouping: plan.nodes.filter(\.requiresVerifiedCompletion), by: { $0.clusterPlacement?.placementID })
            let teardown = plan.clusterScope?.down != nil
            let teardownNodes = teardown ? Dictionary(grouping: plan.nodes, by: { $0.clusterPlacement?.placementID }) : [:]
            let teardownSteps = teardown ? try store.operationGroupSteps.load(groupID: group.id).filter { $0.direction == .forward } : []
            let latestTeardownSteps = Dictionary(grouping: teardownSteps, by: \.stepKey).compactMapValues(\.last)
            let adapter = try runtime(plan.providerID)
            let capability = try await adapter.capabilitySnapshot()
            guard capability.descriptor.providerID == plan.providerID else {
                throw RuntimeInventoryError.invalidAuthority
            }
            let observedAt = Date()
            let inventory = try await adapter.inventory()
            switch (plan.providerID, inventory.authority) {
            case (.appleContainerCLI, .appleContainerCLIRuntimeList),
                 (.appleContainerization, .appleContainerizationRuntimeList): break
            default: throw RuntimeInventoryError.invalidAuthority
            }
            let rollouts = ClusterWorkerRolloutPreparationRepository(store: store)
            var facts: [ClusterDependencyFact] = []
            for (target, service) in zip(targets, serviceForTarget) {
                try Task.checkCancellation()
                let planned = newRevisions[target.placementID, default: []]
                let promoted = try teardown || retained != nil ? nil : rollouts.promotedCandidate(for: target, assignment: assignment, authority: authority)
                let teardownActions = teardownNodes[target.placementID, default: []]
                let teardownStops = teardownActions.filter { $0.action == .stop }
                let teardownVerified = teardownActions.allSatisfy { node in
                    guard let step = latestTeardownSteps[node.key] else { return false }
                    return step.status == .succeeded && step.plannedActionType == node.action.rawValue &&
                        step.resourceIdentifier == node.resourceIdentifier
                }
                let matches = owners.filter { owner in
                    owner.clusterPlacement?.placementID == target.placementID && owner.clusterPlacement?.epoch == target.placementEpoch &&
                        owner.serviceName == service.name && owner.providerGeneration == plan.providerGeneration &&
                        RuntimeProviderBinding.stableID(for: owner.runtimeAdapter) == plan.providerID &&
                        (retained?.matches(owner) ?? true) &&
                        (planned.isEmpty || planned.contains { $0.resourceUUID == owner.resourceUUID } ||
                            promoted?.ownership.resourceUUID == owner.resourceUUID) &&
                        teardownStops.allSatisfy { stop in
                            stop.resourceUUID == owner.resourceUUID && stop.resourceGeneration == owner.resourceGeneration &&
                                stop.resourceIdentifier == owner.resourceIdentifier
                        }
                }
                let observation = if teardownVerified, matches.count == 1, let owner = matches.first {
                    try await observe(
                        owner, service: service, desired: desiredByPlacement[target.placementID], groupID: evidenceGroup.id,
                        inventory: inventory, adapter: adapter, capability: capability, project: binding.projectUUID,
                        completionStarts: completionStarts[target.placementID, default: []], teardown: teardown,
                        promoted: promoted
                    )
                } else {
                    Observation(state: .unavailable, resource: nil)
                }
                try Task.checkCancellation()
                facts.append(try accepted.facts.recordLocal(
                    target: target, state: observation.state, resourceUUID: observation.resource,
                    assignment: assignment, observedAt: observation.recheckedAt ?? observedAt, now: Date(), authority: authority
                ))
            }
            return facts
        }
    }

    private struct RetainedEvidence {
        let group: OperationGroupRecord
        let plan: LifecyclePlan
        let ownedPlacements: [UUID?: [LifecyclePlanNode]]

        func matches(_ owner: OwnershipRecord) -> Bool {
            guard let placement = owner.clusterPlacement else { return false }
            return ownedPlacements[placement.placementID, default: []].contains { node in
                node.clusterPlacement == placement && node.resourceUUID == owner.resourceUUID &&
                    node.resourceIdentifier == owner.resourceIdentifier && node.resourceGeneration == owner.resourceGeneration &&
                    node.fencingToken == owner.fencingToken
            }
        }
    }

    private func retainedReadinessEvidence(
        currentPlan: LifecyclePlan, group: OperationGroupRecord, assignment: ClusterAcceptedAssignment,
        journal: ClusterWorkerAssignmentJournal, authority: ClusterWorkerAssignmentAuthority
    ) throws -> RetainedEvidence? {
        guard currentPlan.clusterScope?.supersededStop != nil else { return nil }
        guard currentPlan.command == .stop, group.groupKind == "lifecycle-v1", group.plannedActionType == "stop", group.status == .succeeded,
              group.checkpoint == "verified", group.lockOwner == nil, group.lockExpiresAt == nil else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        let source = try journal.verifiedStopOwnershipSource(assignment, authority: authority)
        guard let up = try store.operationGroups.latest(groupIdempotencyKey: source.binding.nodePlanSHA256),
              up.groupKind == "lifecycle-v1", up.plannedActionType == "up", up.status == .succeeded,
              up.checkpoint == "verified", up.lockOwner == nil, up.lockExpiresAt == nil,
              up.operationID == source.clusterOperationUUID.uuidString.lowercased(), up.planHash == source.binding.nodePlanSHA256,
              up.fencingToken == source.binding.fencingToken.uuidString.lowercased() else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        let plan = try LifecyclePersistedIntentCodec.decode(up.intentJSONRedacted)
        guard plan.command == .up else { throw ClusterAssignmentStateError.invalidBinding }
        _ = try ClusterAssignedLifecycleAuthority(assignment: source, session: authority, store: store, plan: plan)
        let original = try ClusterSupersededStopPlan.placementMap(source.inputs, project: source.binding.projectUUID)
        let replacement = try ClusterSupersededStopPlan.placementMap(assignment.inputs, project: assignment.binding.projectUUID)
        let retained = Set(original.replicas).intersection(replacement.replicas).filter { $0.nodeUUID == assignment.nodeUUID }
        let placements = Set(retained.map { $0.placementID(projectUUID: assignment.binding.projectUUID) })
        let nodes = plan.nodes.filter { node in
            (node.action == .create || node.action == .start) &&
                node.clusterPlacement.map { placements.contains($0.placementID.uuidString.lowercased()) } == true
        }
        return RetainedEvidence(group: up, plan: plan, ownedPlacements: Dictionary(grouping: nodes) { $0.clusterPlacement?.placementID })
    }

    private struct Observation {
        let state: ClusterDependencyState
        let resource: UUID?
        var recheckedAt: Date? = nil
    }

    private func observe(
        _ owner: OwnershipRecord, service: HostwrightService, desired: DesiredRuntimeService?, groupID: String,
        inventory: RuntimeInventory, adapter: any RuntimeAdapter, capability: RuntimeCapabilitySnapshot, project: UUID,
        completionStarts: [LifecyclePlanNode], teardown: Bool,
        promoted: ClusterWorkerRolloutPreparationRepository.Candidate?
    ) async throws -> Observation {
        let provider = capability.descriptor.providerID
        let unavailable = Observation(state: .unavailable, resource: nil)
        let projectID = project.uuidString.lowercased()
        guard owner.projectResourceUUID == projectID, let resource = UUID(uuidString: owner.resourceUUID) else { return unavailable }
        let evidence = RuntimeInventoryOwnershipEvidence(
            resourceUUID: owner.resourceUUID, projectUUID: projectID, resourceGeneration: owner.resourceGeneration,
            projectGeneration: owner.projectGeneration, providerID: provider,
            providerGeneration: owner.providerGeneration, fencingToken: owner.fencingToken
        )
        func ownedContainer(in snapshot: RuntimeInventory) -> RuntimeInventoryContainer? {
            guard snapshot.authority == inventory.authority else { return nil }
            let matches = snapshot.containers.filter {
                $0.ownership?.resourceUUID == owner.resourceUUID || $0.name == owner.resourceIdentifier || $0.runtimeID == owner.resourceIdentifier
            }
            guard matches.count == 1, let container = matches.first, container.ownership == evidence,
                  container.name == owner.resourceIdentifier || container.runtimeID == owner.resourceIdentifier else { return nil }
            if let promoted {
                guard promoted.ownership == evidence, promoted.resourceIdentifier == owner.resourceIdentifier,
                      UUID(uuidString: container.runtimeID) == promoted.instanceUUID else { return nil }
            }
            return container
        }
        func allowsReady(_ container: RuntimeInventoryContainer) -> Bool {
            [.notConfigured, .unsupported].contains(container.health.availability) || container.health.state == .healthy
        }
        guard let container = ownedContainer(in: inventory) else { return unavailable }
        switch container.lifecycle {
        case .running:
            guard service.health == nil, allowsReady(container) else {
                return Observation(state: .started, resource: resource)
            }
            guard service.probes.startup != nil || service.probes.readiness != nil else {
                return Observation(state: .ready, resource: resource)
            }
            guard let desired else { return Observation(state: .started, resource: resource) }
            let ready = try await probe(.init(
                groupID: groupID, owner: owner, desired: desired, native: container, capability: capability
            ))
            let recheckedAt = Date()
            let latest = try await adapter.inventory()
            guard let current = ownedContainer(in: latest), current.lifecycle == .running,
                  current.runtimeID == container.runtimeID, current.ports == container.ports else {
                return Observation(state: .unavailable, resource: nil, recheckedAt: recheckedAt)
            }
            return Observation(
                state: ready && allowsReady(current) ? .ready : .started, resource: resource, recheckedAt: recheckedAt
            )
        case .stopped:
            return Observation(state: .stopped, resource: resource)
        case .exited:
            if teardown { return Observation(state: .stopped, resource: resource) }
            let exact = completionStarts.filter {
                $0.clusterPlacement == owner.clusterPlacement && $0.resourceUUID == owner.resourceUUID &&
                    $0.resourceIdentifier == owner.resourceIdentifier && $0.resourceGeneration == owner.resourceGeneration &&
                    $0.fencingToken == owner.fencingToken
            }
            guard exact.count == 1, let node = exact.first,
                  let verified = try store.operationGroupSteps.latest(groupID: groupID, stepKey: node.key),
                  verified.direction == .forward, verified.plannedActionType == node.action.rawValue,
                  verified.status == .succeeded, verified.resourceIdentifier == owner.resourceIdentifier,
                  try LifecycleCompletionCheckpointStore(store: store).load(node: node, groupID: groupID)?.0 == .succeeded else {
                return unavailable
            }
            return Observation(state: .completed, resource: resource)
        default:
            return unavailable
        }
    }
}
