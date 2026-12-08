import Foundation
import HostwrightManifest
import HostwrightRuntime
import HostwrightState

package struct ClusterNativeReplicaInstance: Hashable, Sendable {
    let runtimeID: String
    let name: String
    let timestamps: RuntimeContainerTimestamps?

    package init?(_ container: RuntimeInventoryContainer) {
        guard UUID(uuidString: container.runtimeID) != nil || container.timestamps != nil else { return nil }
        runtimeID = container.runtimeID
        name = container.name
        timestamps = container.timestamps
    }
}

package struct ClusterAssignedReadinessProbeContext: Sendable {
    package let groupID: String
    package let owner: OwnershipRecord
    package let desired: DesiredRuntimeService
    package let native: RuntimeInventoryContainer
    package let capability: RuntimeCapabilitySnapshot
    package let runtime: (any RuntimeAdapter)?
    package let promoted: Bool

    package init(
        groupID: String, owner: OwnershipRecord, desired: DesiredRuntimeService,
        native: RuntimeInventoryContainer, capability: RuntimeCapabilitySnapshot, runtime: (any RuntimeAdapter)? = nil,
        promoted: Bool = false
    ) {
        self.groupID = groupID
        self.owner = owner
        self.desired = desired
        self.native = native
        self.capability = capability
        self.runtime = runtime
        self.promoted = promoted
    }
}

package struct ClusterAssignedReadinessCollection: Sendable {
    let store: SQLiteStateStore
    let runtime: @Sendable (RuntimeProviderID) throws -> any RuntimeAdapter
    private let allowRecordingInventory: Bool
    private let probe: @Sendable (ClusterAssignedReadinessProbeContext) async throws -> Bool

    package init(
        store: SQLiteStateStore, runtime: @escaping @Sendable (RuntimeProviderID) throws -> any RuntimeAdapter,
        allowRecordingInventory: Bool = false,
        probe: @escaping @Sendable (ClusterAssignedReadinessProbeContext) async throws -> Bool = { _ in false }
    ) {
        self.store = store
        self.runtime = runtime
        self.allowRecordingInventory = allowRecordingInventory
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
            let (group, plan) = try readinessPlan(assignment)
            let accepted = try ClusterAssignedLifecycleAuthority(assignment: assignment, session: authority, store: store, plan: plan)
            if plan.command == .remove {
                return try await collectRemoval(targets, assignment: assignment, group: group, plan: plan) { target, resource, observedAt in
                    try accepted.facts.recordLocal(target: target, state: resource == nil ? .unavailable : .removed,
                        resourceUUID: resource, assignment: assignment, observedAt: observedAt, now: Date(), authority: authority)
                }
            }
            let retained = try retainedReadinessEvidence(currentPlan: plan, group: group, assignment: assignment,
                                                         journal: journal, authority: authority)
            let rollouts = ClusterWorkerRolloutPreparationRepository(store: store)
            return try await collectNative(targets, assignment: assignment, group: group, currentPlan: plan,
                retained: retained, allowRecordingInventory: allowRecordingInventory, promotion: { target in
                    try rollouts.promotedCandidate(for: target, assignment: assignment, authority: authority)
                }, record: { target, observation, observedAt in
                    try accepted.facts.recordLocal(target: target, state: observation.state, resourceUUID: observation.resource,
                        assignment: assignment, observedAt: observedAt, now: Date(), authority: authority)
                })
        }
    }

    package func collectControlUp(
        _ targets: [ClusterDependencyTarget], binding: ClusterAssignmentBinding, operation: UUID,
        authority: ClusterWorkerRemovalAuthority, forRolloutBudget: Bool = false, authorize: () throws -> Void
    ) async throws -> [ClusterDependencyFact] {
        guard (1...256).contains(targets.count), Set(targets).count == targets.count else {
            throw ClusterDependencyFactError.invalidFact
        }
        let journal = ClusterInitialUpJournal(store: store)
        return try await StateUpgradeService(store: store).withSerializedLifecycleMutation(lockWaitMilliseconds: 30_000) {
            try authorize()
            let assignment = try journal.requireControlAssignment(binding: binding, operation: operation, authority: authority,
                                                                   forRolloutBudget: forRolloutBudget)
            let (group, plan) = try readinessPlan(assignment)
            let scope = try ClusterAssignedLifecycleAuthority.requireScope(plan, assignment: assignment)
            guard plan.command == .up, scope.down == nil, scope.supersededStop == nil else {
                throw ClusterAssignmentStateError.invalidBinding
            }
            let facts = ClusterDependencyFactRepository(store: store)
            let rollouts = ClusterDisruptionPermitRepository(store: store)
            return try await collectNative(targets, assignment: assignment, group: group, currentPlan: plan, retained: nil,
                allowRecordingInventory: allowRecordingInventory, promotion: { target in
                    try rollouts.promotedControlCandidate(for: target, operation: operation, authority: authority, now: Date())
                }, record: { target, observation, observedAt in
                    try authorize()
                    return try facts.recordControlUp(target: target, state: observation.state, resourceUUID: observation.resource,
                        assignment: assignment, observedAt: observedAt, now: Date(), authority: authority,
                        forRolloutBudget: forRolloutBudget)
                })
        }
    }

    package func collectControlDown(
        _ targets: [ClusterDependencyTarget], binding: ClusterAssignmentBinding, operation: UUID,
        predecessor: ClusterAssignmentBinding, previousOperation: UUID, schedule: ClusterDownReplicaSchedule,
        authority: ClusterWorkerRemovalAuthority, kind: ClusterInitialUpJournal.TeardownKind = .down, authorize: () throws -> Void
    ) async throws -> [ClusterDependencyFact] {
        guard (1...256).contains(targets.count), Set(targets).count == targets.count else {
            throw ClusterDependencyFactError.invalidFact
        }
        let journal = ClusterInitialUpJournal(store: store)
        return try await StateUpgradeService(store: store).withSerializedLifecycleMutation(lockWaitMilliseconds: 30_000) {
            try authorize()
            let assignment = try journal.requireControlTeardownSource(binding: binding, operation: operation, predecessor: predecessor,
                previousOperation: previousOperation, placements: Set(targets.map(\.placementID)), schedule: schedule, authority: authority, kind: kind)
            let (group, plan) = try readinessPlan(assignment)
            let scope = try ClusterAssignedLifecycleAuthority.requireScope(plan, assignment: assignment)
            guard plan.command.rawValue == kind.rawValue, let down = scope.down, down.assignmentUUID == binding.assignmentUUID,
                  down.previousAssignmentUUID == predecessor.assignmentUUID, down.previousOperationUUID == previousOperation,
                  try down.scheduleSHA256 == schedule.sha256() else { throw ClusterAssignmentStateError.invalidBinding }
            let facts = ClusterDependencyFactRepository(store: store)
            return try await collectNative(targets, assignment: assignment, group: group, currentPlan: plan, retained: nil,
                allowRecordingInventory: allowRecordingInventory, controlPredecessorFence: predecessor.fencingToken, promotion: { _ in nil },
                record: { target, observation, observedAt in
                    try authorize()
                    let stopped = observation.state == .stopped
                    return try facts.recordControlDown(target: target, state: stopped ? .stopped : .unavailable,
                        resourceUUID: stopped ? observation.resource : nil, assignment: assignment, predecessor: predecessor,
                        previousOperation: previousOperation, schedule: schedule, observedAt: observedAt, now: Date(), authority: authority, kind: kind)
                })
        }
    }

    package func collectControlStart(
        _ targets: [ClusterDependencyTarget], binding: ClusterAssignmentBinding, start: ClusterControlStart,
        authority: ClusterWorkerRemovalAuthority, authorize: () throws -> Void
    ) async throws -> [ClusterDependencyFact] {
        guard (1...256).contains(targets.count), Set(targets).count == targets.count else {
            throw ClusterDependencyFactError.invalidFact
        }
        let journal = ClusterInitialUpJournal(store: store)
        return try await StateUpgradeService(store: store).withSerializedLifecycleMutation(lockWaitMilliseconds: 30_000) {
            try authorize()
            let assignment = try start.requireAssignment(journal: journal, binding: binding, operation: start.plan.operationUUID, authority: authority)
            let (group, plan) = try readinessPlan(assignment)
            let scope = try ClusterAssignedLifecycleAuthority.requireScope(plan, assignment: assignment)
            let startedPlacements = Set(plan.nodes.filter { $0.action == .start }.compactMap { $0.clusterPlacement?.placementID })
            guard plan.command == .start, try scope.start == start.scope(journal: journal, authority: authority),
                  Set(targets.map(\.placementID)).isSubset(of: startedPlacements) else { throw ClusterAssignmentStateError.invalidBinding }
            let facts = ClusterDependencyFactRepository(store: store)
            return try await collectNative(targets, assignment: assignment, group: group, currentPlan: plan, retained: nil,
                allowRecordingInventory: allowRecordingInventory, promotion: { _ in nil }, record: { target, observation, observedAt in
                    try authorize()
                    return try facts.recordControlStart(target: target, state: observation.state, resourceUUID: observation.resource,
                        assignment: assignment, plan: start.plan, schedule: start.schedule, observedAt: observedAt, now: Date(), authority: authority)
                })
        }
    }

    func readinessPlan(_ assignment: ClusterAcceptedAssignment) throws -> (OperationGroupRecord, LifecyclePlan) {
        let binding = assignment.binding
        guard let group = try store.operationGroups.latest(groupIdempotencyKey: binding.nodePlanSHA256),
              [.active, .interrupted, .succeeded].contains(group.status),
              group.operationID == assignment.clusterOperationUUID.uuidString.lowercased(), group.planHash == binding.nodePlanSHA256,
              group.fencingToken == binding.fencingToken.uuidString.lowercased() else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        return (group, try LifecyclePersistedIntentCodec.decode(group.intentJSONRedacted))
    }

    private func collectNative(
        _ targets: [ClusterDependencyTarget], assignment: ClusterAcceptedAssignment, group: OperationGroupRecord, currentPlan: LifecyclePlan,
        retained: RetainedEvidence?, allowRecordingInventory: Bool, controlPredecessorFence: UUID? = nil,
        promotion: (ClusterDependencyTarget) throws -> ClusterWorkerRolloutPreparationRepository.Candidate?,
        record: (ClusterDependencyTarget, Observation, Date) throws -> ClusterDependencyFact
    ) async throws -> [ClusterDependencyFact] {
        let binding = assignment.binding
        let controlFences = [binding.fencingToken, controlPredecessorFence].compactMap { $0?.uuidString.lowercased() }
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
        let retainedStart = plan.clusterScope?.start != nil
        let retainedTransition = teardown || retainedStart
        let transitionNodes = retainedTransition ? Dictionary(grouping: plan.nodes, by: { $0.clusterPlacement?.placementID }) : [:]
        let transitionSteps = retainedTransition ? try store.operationGroupSteps.load(groupID: group.id).filter { $0.direction == .forward } : []
        let latestTransitionSteps = Dictionary(grouping: transitionSteps, by: \.stepKey).compactMapValues(\.last)
        let adapter = try runtime(plan.providerID)
        let capability = try await adapter.capabilitySnapshot()
        guard capability.descriptor.providerID == plan.providerID else {
            throw RuntimeInventoryError.invalidAuthority
        }
        let observedAt = Date()
        let inventory = try await adapter.inventory()
        switch plan.providerID {
        case .appleContainerCLI where inventory.authority.allowsAppleContainerCLIObservation(allowRecording: allowRecordingInventory): break
        case .appleContainerization where inventory.authority == .appleContainerizationRuntimeList: break
        default: throw RuntimeInventoryError.invalidAuthority
        }
        var facts: [ClusterDependencyFact] = []
        for (target, service) in zip(targets, serviceForTarget) {
            try Task.checkCancellation()
            let planned = newRevisions[target.placementID, default: []]
            let promoted = try retainedTransition || retained != nil ? nil : promotion(target)
            let transitionActions = transitionNodes[target.placementID, default: []]
            let mutations = transitionActions.filter { $0.action == .stop || $0.action == .start }
            let retainedWitness = retainedTransition && !mutations.isEmpty
            let transitionVerified = transitionActions.allSatisfy { node in
                guard let step = latestTransitionSteps[node.key] else { return false }
                return step.status == .succeeded && step.plannedActionType == node.action.rawValue &&
                    step.resourceIdentifier == node.resourceIdentifier
            }
            let matches = owners.filter { owner in
                owner.clusterPlacement?.placementID == target.placementID && owner.clusterPlacement?.epoch == target.placementEpoch &&
                    (assignment.nodeUUID != assignment.controlNodeUUID || controlFences.contains(owner.fencingToken) || retainedWitness) &&
                    owner.serviceName == service.name && owner.providerGeneration == plan.providerGeneration &&
                    RuntimeProviderBinding.stableID(for: owner.runtimeAdapter) == plan.providerID &&
                    (retained?.matches(owner) ?? true) &&
                    (planned.isEmpty || planned.contains { $0.resourceUUID == owner.resourceUUID } ||
                        promoted?.ownership.resourceUUID == owner.resourceUUID) &&
                    mutations.allSatisfy { node in
                        node.resourceUUID == owner.resourceUUID && node.resourceGeneration == owner.resourceGeneration &&
                            node.resourceIdentifier == owner.resourceIdentifier
                    }
            }
            let observation = if transitionVerified, matches.count == 1, let owner = matches.first {
                try await observe(
                    owner, service: service, desired: desiredByPlacement[target.placementID], groupID: evidenceGroup.id,
                    inventory: inventory, adapter: adapter, capability: capability, project: binding.projectUUID,
                    completionStarts: completionStarts[target.placementID, default: []], teardown: teardown,
                    promoted: promoted, authorizedOperationFence: retainedTransition ? binding.fencingToken : nil
                )
            } else {
                Observation(state: .unavailable, resource: nil)
            }
            try Task.checkCancellation()
            facts.append(try record(target, observation, observation.recheckedAt ?? observedAt))
        }
        return facts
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
        promoted: ClusterWorkerRolloutPreparationRepository.Candidate?, authorizedOperationFence: UUID?
    ) async throws -> Observation {
        let provider = capability.descriptor.providerID
        let unavailable = Observation(state: .unavailable, resource: nil)
        let projectID = project.uuidString.lowercased()
        guard owner.projectResourceUUID == projectID, let resource = UUID(uuidString: owner.resourceUUID) else { return unavailable }
        func ownedContainer(in snapshot: RuntimeInventory) -> RuntimeInventoryContainer? {
            guard snapshot.authority == inventory.authority else { return nil }
            return Self.ownedContainer(in: snapshot, owner: owner, provider: provider, promoted: promoted) ??
                authorizedOperationFence.flatMap { fence in
                    Self.ownedContainer(in: snapshot, owner: owner, provider: provider, promoted: nil,
                                        authorizedFence: fence.uuidString.lowercased())
                }
        }
        guard let container = ownedContainer(in: inventory) else { return unavailable }
        switch container.lifecycle {
        case .running:
            guard service.health == nil, Self.inventoryReadiness(container) != nil else {
                return Observation(state: .started, resource: resource)
            }
            guard service.probes.startup != nil || service.probes.readiness != nil else {
                return Observation(state: .ready, resource: resource)
            }
            guard let desired, let instance = ClusterNativeReplicaInstance(container) else {
                return Observation(state: .started, resource: resource)
            }
            let ready = try await probe(.init(
                groupID: groupID, owner: owner, desired: desired, native: container, capability: capability, runtime: adapter,
                promoted: promoted?.instanceUUID == UUID(uuidString: container.runtimeID) && promoted != nil
            ))
            let recheckedAt = Date()
            let latest = try await passiveInventory(adapter, provider: provider)
            guard let current = ownedContainer(in: latest), current.lifecycle == .running,
                  ClusterNativeReplicaInstance(current) == instance, current.ports == container.ports else {
                return Observation(state: .unavailable, resource: nil, recheckedAt: recheckedAt)
            }
            return Observation(
                state: ready && Self.inventoryReadiness(current) != nil ? .ready : .started, resource: resource, recheckedAt: recheckedAt
            )
        case .stopped:
            return Observation(state: .stopped, resource: resource)
        case .exited:
            if teardown { return Observation(state: .stopped, resource: resource) }
            let exact = completionStarts.filter {
                $0.clusterPlacement == owner.clusterPlacement && $0.resourceUUID == owner.resourceUUID &&
                    $0.resourceIdentifier == owner.resourceIdentifier && $0.resourceGeneration == owner.resourceGeneration &&
                    ($0.fencingToken == owner.fencingToken || $0.fencingToken == authorizedOperationFence?.uuidString.lowercased())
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

    private static func inventoryReadiness(_ container: RuntimeInventoryContainer) -> ClusterReplicaObservation.Native.Readiness? {
        guard container.lifecycle == .running else { return nil }
        switch (container.health.availability, container.health.state) {
        case (.available, .healthy): return .nativeHealth
        case (.notConfigured, nil), (.unsupported, nil): return .runningWithoutHealthChecks
        default: return nil
        }
    }
}

extension ClusterAssignedReadinessCollection {
    struct ReplicaSample {
        let observation: ClusterReplicaObservation
        let instance: ClusterNativeReplicaInstance?
        let ownership: RuntimeInventoryOwnershipEvidence?
    }

    package func observeReplicas(
        _ targets: [ClusterDependencyTarget], binding: ClusterAssignmentBinding, operationUUID: UUID,
        authority: ClusterWorkerAssignmentAuthority
    ) async throws -> [ClusterReplicaObservation] {
        guard (1...4).contains(targets.count), Set(targets).count == targets.count else {
            throw ClusterDependencyFactError.invalidFact
        }
        let journal = ClusterWorkerAssignmentJournal(store: store)
        guard let assignment = try journal.current(project: binding.projectUUID), assignment.binding == binding,
              assignment.clusterOperationUUID == operationUUID else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        try journal.requireCurrent(assignment, authority: authority)
        return try await sampleWorkerReplicas(targets, assignment: assignment, journal: journal, authority: authority).map(\.observation)
    }

    func sampleWorkerReplicas(
        _ targets: [ClusterDependencyTarget], assignment: ClusterAcceptedAssignment, journal: ClusterWorkerAssignmentJournal,
        authority: ClusterWorkerAssignmentAuthority, runsReadinessProbes: Bool = true
    ) async throws -> [ReplicaSample] {
        let (group, plan) = try verifiedReplicaPlan(assignment)
        let accepted = try ClusterAssignedLifecycleAuthority(assignment: assignment, session: authority, store: store, plan: plan)
        let retained = try retainedReadinessEvidence(currentPlan: plan, group: group, assignment: assignment,
                                                     journal: journal, authority: authority)
        let rollouts = ClusterWorkerRolloutPreparationRepository(store: store)
        let observations = try await observeNativeReplicas(targets, assignment: assignment, plan: retained?.plan ?? plan,
                                                           groupID: retained?.group.id ?? group.id, retained: retained,
                                                           runsReadinessProbes: runsReadinessProbes) { target in
            try retained == nil ? rollouts.promotedCandidate(for: target, assignment: assignment, authority: authority) : nil
        }
        try accepted.requireCurrent()
        return observations
    }

    package func observeControlReplicas(
        _ targets: [ClusterDependencyTarget], expected: ClusterInitialUpJournal.ProjectStatus,
        authority: ClusterWorkerRemovalAuthority, authorize: @Sendable () throws -> Void
    ) async throws -> [ClusterReplicaObservation] {
        try await sampleControlReplicas(targets, expected: expected, authority: authority, authorize: authorize).map(\.observation)
    }

    func sampleControlReplicas(
        _ targets: [ClusterDependencyTarget], expected: ClusterInitialUpJournal.ProjectStatus,
        authority: ClusterWorkerRemovalAuthority, authorize: @Sendable () throws -> Void, runsReadinessProbes: Bool = true
    ) async throws -> [ReplicaSample] {
        guard (1...4).contains(targets.count), Set(targets).count == targets.count,
              let selected = expected.nodes[authority.controlNodeUUID], selected.outcome == .executed else {
            throw ClusterDependencyFactError.invalidFact
        }
        let journal = ClusterInitialUpJournal(store: store)
        let binding = selected.binding
        try authorize()
        guard try journal.projectStatus(project: binding.projectUUID, authority: authority) == expected else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        let assignment = ClusterAcceptedAssignment(binding: binding, inputs: expected.inputs, nodeUUID: authority.controlNodeUUID,
            controlNodeUUID: authority.controlNodeUUID, clusterOperationUUID: selected.operation)
        let (group, plan) = try verifiedReplicaPlan(assignment)
        let scope = try ClusterAssignedLifecycleAuthority.requireScope(plan, assignment: assignment)
        guard scope.supersededStop == nil else { throw ClusterAssignmentStateError.invalidBinding }
        let predecessorFence: UUID?
        switch (expected.operationKind, plan.command, scope.down) {
        case ("up", .up, nil): predecessorFence = nil
        case ("start", .start, nil):
            guard scope.start?.assignmentUUID == binding.assignmentUUID else { throw ClusterAssignmentStateError.invalidBinding }
            predecessorFence = nil
        case ("down", .down, let down?), ("stop", .stop, let down?):
            guard down.assignmentUUID == binding.assignmentUUID,
                  let running = try journal.stoppedPredecessorForStatus(project: binding.projectUUID, operation: selected.operation, authority: authority),
                  running.operationUUID == down.previousOperationUUID,
                  let prior = running.assignments[authority.controlNodeUUID], prior.assignmentUUID == down.previousAssignmentUUID else {
                throw ClusterAssignmentStateError.staleAssignment
            }
            predecessorFence = prior.fencingToken
        default: throw ClusterAssignmentStateError.invalidBinding
        }
        let rollouts = ClusterDisruptionPermitRepository(store: store)
        let observations = try await observeNativeReplicas(targets, assignment: assignment, plan: plan, groupID: group.id, retained: nil,
                                                            predecessorFence: predecessorFence, runsReadinessProbes: runsReadinessProbes) { target in
            try rollouts.promotedControlCandidate(for: target, operation: selected.operation, authority: authority, now: Date())
        }
        try authorize()
        guard try journal.projectStatus(project: binding.projectUUID, authority: authority) == expected else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        return observations
    }

    func verifiedReplicaPlan(_ assignment: ClusterAcceptedAssignment) throws -> (OperationGroupRecord, LifecyclePlan) {
        let binding = assignment.binding
        guard let group = try store.operationGroups.latest(groupIdempotencyKey: binding.nodePlanSHA256),
              group.status == .succeeded, group.checkpoint == "verified", group.lockOwner == nil, group.lockExpiresAt == nil,
              group.operationID == assignment.clusterOperationUUID.uuidString.lowercased(), group.planHash == binding.nodePlanSHA256,
              group.fencingToken == binding.fencingToken.uuidString.lowercased() else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        return (group, try LifecyclePersistedIntentCodec.decode(group.intentJSONRedacted))
    }

    private func observeNativeReplicas(
        _ targets: [ClusterDependencyTarget], assignment: ClusterAcceptedAssignment, plan: LifecyclePlan, groupID: String,
        retained: RetainedEvidence?, predecessorFence: UUID? = nil, runsReadinessProbes: Bool,
        promotion: (ClusterDependencyTarget) throws -> ClusterWorkerRolloutPreparationRepository.Candidate?
    ) async throws -> [ReplicaSample] {
        let binding = assignment.binding
        let placements = try ClusterSupersededStopPlan.placementMap(assignment.inputs, project: binding.projectUUID)
        let local = Dictionary(grouping: placements.replicas.filter { $0.nodeUUID == assignment.nodeUUID }) {
            $0.placementID(projectUUID: binding.projectUUID)
        }
        let expected = try targets.map { target in
            guard target.projectUUID == binding.projectUUID, target.nodeUUID == assignment.nodeUUID,
                  target.assignmentGeneration == binding.generation,
                  let replicas = local[target.placementID.uuidString.lowercased()],
                  replicas.count == 1, let replica = replicas.first, replica.epoch == target.placementEpoch else {
                throw ClusterDependencyFactError.unauthorizedSource
            }
            return replica
        }
        let manifest = try ManifestValidator.validated(assignment.inputs.canonicalManifest)
        guard let projectName = manifest.project else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        let services = Dictionary(uniqueKeysWithValues: manifest.services.map { ($0.name, $0) })
        let owners = try store.ownership.clusterContainers(projectUUID: binding.projectUUID, nodeUUID: assignment.nodeUUID)
        let adapter = try runtime(plan.providerID)
        let snapshot = try await passiveInventory(adapter, provider: plan.providerID)
        let timestamp = Int64(Date().timeIntervalSince1970 * 1_000)
        let candidates = Dictionary(grouping: plan.nodes, by: { $0.clusterPlacement?.placementID })
        let nodeFence = binding.fencingToken.uuidString.lowercased()
        let retainedStart = plan.clusterScope?.start?.assignmentUUID == binding.assignmentUUID
        let retainedTeardown = plan.clusterScope?.down?.assignmentUUID == binding.assignmentUUID
        var samples: [ReplicaSample] = []
        for (target, replica) in zip(targets, expected) {
            try Task.checkCancellation()
            let unavailable = ReplicaSample(observation: .init(target: target, observation: nil, unavailableAtMilliseconds: timestamp),
                                            instance: nil, ownership: nil)
            let planned = candidates[target.placementID, default: []]
            let promoted = try promotion(target)
            let matching = try owners.filter { owner in
                guard owner.clusterPlacement?.placementID == target.placementID,
                      owner.clusterPlacement?.epoch == target.placementEpoch, owner.serviceName == replica.serviceName,
                      owner.identityVersion == RuntimeManagedResourceIdentity.currentVersion,
                      owner.projectResourceUUID == binding.projectUUID.uuidString.lowercased(),
                      owner.providerGeneration == plan.providerGeneration,
                      RuntimeProviderBinding.stableID(for: owner.runtimeAdapter) == plan.providerID,
                      try OwnershipAuthorityMetadata.decode(from: owner.metadataJSONRedacted)?.deletionTimestamp == nil else { return false }
                if let retained { return retained.matches(owner) }
                if let promoted, promoted.ownership.resourceUUID == owner.resourceUUID { return true }
                if let predecessorFence, owner.fencingToken == predecessorFence.uuidString.lowercased() { return true }
                return owner.fencingToken == plan.clusterScope?.fencingToken.uuidString.lowercased() ||
                    planned.contains {
                        $0.resourceUUID == owner.resourceUUID && $0.resourceGeneration == owner.resourceGeneration &&
                            $0.resourceIdentifier == owner.resourceIdentifier &&
                            ($0.fencingToken == owner.fencingToken ||
                             ($0.fencingToken == nodeFence && ((retainedStart && $0.action == .start) ||
                                                              (retainedTeardown && $0.action == .stop))))
                    }
            }
            guard matching.count == 1, let owner = matching.first, let resource = UUID(uuidString: owner.resourceUUID) else {
                samples.append(unavailable)
                continue
            }
            let allowsOperationFence = retainedStart || retainedTeardown || predecessorFence != nil
            let activeFence = allowsOperationFence ? nodeFence : nil
            guard let native = Self.ownedContainer(in: snapshot, owner: owner, provider: plan.providerID, promoted: promoted) ??
                activeFence.flatMap({ Self.ownedContainer(in: snapshot, owner: owner, provider: plan.providerID,
                    promoted: nil, authorizedFence: $0) }) else {
                samples.append(unavailable)
                continue
            }
            let identity = RuntimeServiceIdentity(projectName: projectName, serviceName: replica.serviceName,
                instanceName: replica.replicaIndex == 0 ? nil : "replica-\(replica.replicaIndex)")
            let labels = Dictionary(native.labels.map { ($0.key, $0.value) }, uniquingKeysWith: { first, _ in first })
            guard labels.count == native.labels.count,
                  RuntimeManagedResourceIdentity.labelsMatch(labels, identity: identity, resourceIdentifier: owner.resourceIdentifier) else {
                samples.append(unavailable)
                continue
            }
            var readiness: ClusterReplicaObservation.Native.Readiness?
            var observedAt = timestamp
            if let service = services[replica.serviceName], service.health == nil {
                if service.probes.startup == nil && service.probes.readiness == nil {
                    readiness = Self.inventoryReadiness(native)
                } else if runsReadinessProbes, plan.providerID == .appleContainerization, native.lifecycle == .running,
                          let create = planned.first(where: { $0.action == .create }) {
                    let desired = try LifecycleRevisionCodec.decodeRedactedDesiredJSON(create.desiredSpecificationJSONRedacted)
                    let capability = try await adapter.capabilitySnapshot()
                    let sampled = try await observe(owner, service: service, desired: desired, groupID: groupID, inventory: snapshot,
                        adapter: adapter, capability: capability, project: binding.projectUUID, completionStarts: [],
                        teardown: false, promoted: promoted, authorizedOperationFence: allowsOperationFence ? binding.fencingToken : nil)
                    if sampled.state == .unavailable {
                        samples.append(ReplicaSample(observation: .init(target: target, observation: nil,
                            unavailableAtMilliseconds: sampled.recheckedAt.map { Int64($0.timeIntervalSince1970 * 1_000) } ?? timestamp), instance: nil, ownership: nil))
                        continue
                    }
                    if sampled.state == .ready { readiness = .configuredProbe }
                    observedAt = sampled.recheckedAt.map { Int64($0.timeIntervalSince1970 * 1_000) } ?? timestamp
                }
            }
            let observation = ClusterReplicaObservation(target: target, observation: .init(
                lifecycle: native.lifecycle, resourceUUID: resource, health: native.health,
                observedAtMilliseconds: observedAt, runtimeInstanceUUID: UUID(uuidString: native.runtimeID), readiness: readiness
            ))
            samples.append(ReplicaSample(observation: observation, instance: ClusterNativeReplicaInstance(native), ownership: native.ownership))
        }
        return samples
    }

    package func replicaLogs(
        _ target: ClusterDependencyTarget, binding: ClusterAssignmentBinding, operationUUID: UUID, lineLimit: Int,
        authority: ClusterWorkerAssignmentAuthority, authorize: () throws -> Void
    ) async throws -> ClusterReplicaLogRead {
        guard (1...ClusterReplicaLogTail.maximumLines).contains(lineLimit) else { throw ClusterAssignmentStateError.invalidBinding }
        let journal = ClusterWorkerAssignmentJournal(store: store)
        return try await journal.withCurrent(binding, operationUUID: operationUUID, authority: authority) { assignment in
            try await readReplicaLogs(target, assignment: assignment, lineLimit: lineLimit, observe: {
                try await sampleWorkerReplicas([target], assignment: assignment, journal: journal, authority: authority,
                                               runsReadinessProbes: false)
            }, requireCurrent: {
                try authorize()
                try journal.requireCurrent(assignment, authority: authority)
            })
        }
    }

    package func controlReplicaLogs(
        _ target: ClusterDependencyTarget, expected: ClusterInitialUpJournal.ProjectStatus, lineLimit: Int,
        authority: ClusterWorkerRemovalAuthority, authorize: @Sendable () throws -> Void
    ) async throws -> ClusterReplicaLogRead {
        guard (1...ClusterReplicaLogTail.maximumLines).contains(lineLimit), ["up", "start"].contains(expected.operationKind),
              target.nodeUUID == authority.controlNodeUUID, let node = expected.nodes[target.nodeUUID],
              node.outcome == .executed, node.binding.projectUUID == target.projectUUID,
              node.binding.generation == target.assignmentGeneration else { throw ClusterAssignmentStateError.invalidBinding }
        let journal = ClusterInitialUpJournal(store: store)
        let assignment = ClusterAcceptedAssignment(binding: node.binding, inputs: expected.inputs, nodeUUID: target.nodeUUID,
            controlNodeUUID: authority.controlNodeUUID, clusterOperationUUID: node.operation)
        return try await StateUpgradeService(store: store).withSerializedLifecycleMutation {
            try await readReplicaLogs(target, assignment: assignment, lineLimit: lineLimit, observe: {
                try await sampleControlReplicas([target], expected: expected, authority: authority, authorize: authorize,
                                                runsReadinessProbes: false)
            }, requireCurrent: {
                try authorize()
                guard try journal.projectStatus(project: target.projectUUID, authority: authority) == expected else {
                    throw ClusterAssignmentStateError.staleAssignment
                }
            })
        }
    }

    private func readReplicaLogs(
        _ target: ClusterDependencyTarget, assignment: ClusterAcceptedAssignment, lineLimit: Int,
        observe: () async throws -> [ReplicaSample], requireCurrent: () throws -> Void
    ) async throws -> ClusterReplicaLogRead {
        let tail = try await withVerifiedReplica(target, assignment: assignment, observe: observe, requireCurrent: requireCurrent) {
            adapter, _, service in
            let result = try await adapter.logs(for: service, tail: lineLimit)
            guard result.identity == service.identity, (1...lineLimit).contains(result.lineLimit) else {
                throw ClusterAssignmentStateError.staleAssignment
            }
            return try ClusterReplicaLogTail(lineLimit: result.lineLimit, raw: result.text)
        }
        return tail.map(ClusterReplicaLogRead.tail) ?? .exactRedactionUnavailable
    }

    func withVerifiedReplica<Result>(
        _ target: ClusterDependencyTarget, assignment: ClusterAcceptedAssignment,
        observe: () async throws -> [ReplicaSample], requireCurrent: () throws -> Void,
        perform: (any RuntimeAdapter, RuntimeInventoryContainer, ObservedRuntimeService) async throws -> Result
    ) async throws -> Result? {
        let placement = try ClusterSupersededStopPlan.placementMap(assignment.inputs, project: target.projectUUID)
        let manifest = try ManifestValidator.validated(assignment.inputs.canonicalManifest)
        guard let projectName = manifest.project, let replica = placement.replicas.first(where: {
            $0.nodeUUID == target.nodeUUID && $0.epoch == target.placementEpoch
                && $0.placementID(projectUUID: target.projectUUID) == target.placementID.uuidString.lowercased()
        }), let service = manifest.services.first(where: { $0.name == replica.serviceName }) else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        try requireCurrent()
        guard service.secretEnv.isEmpty else { return nil }
        let samples = try await observe()
        guard let sample = samples.first, let observed = sample.observation.observation, let instance = sample.instance,
              let verifiedOwnership = sample.ownership else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        let owners = try store.ownership.clusterContainers(projectUUID: target.projectUUID, nodeUUID: target.nodeUUID).filter {
            $0.clusterPlacement?.placementID == target.placementID && $0.clusterPlacement?.epoch == target.placementEpoch &&
                $0.serviceName == replica.serviceName && UUID(uuidString: $0.resourceUUID) == observed.resourceUUID
        }
        guard owners.count == 1, let owner = owners.first, let provider = RuntimeProviderBinding.stableID(for: owner.runtimeAdapter),
              try OwnershipAuthorityMetadata.decode(from: owner.metadataJSONRedacted)?.deletionTimestamp == nil else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        let adapter = try runtime(provider)
        let identity = RuntimeServiceIdentity(projectName: projectName, serviceName: replica.serviceName,
            instanceName: replica.replicaIndex == 0 ? nil : "replica-\(replica.replicaIndex)")
        let before = try await passiveInventory(adapter, provider: provider)
        guard let native = Self.ownedContainer(in: before, owner: owner, provider: provider, promoted: nil,
                  authorizedFence: verifiedOwnership.fencingToken),
              native.ownership == verifiedOwnership, ClusterNativeReplicaInstance(native) == instance,
              observed.runtimeInstanceUUID != nil ||
                  (provider == .appleContainerCLI && native.runtimeID == owner.resourceIdentifier &&
                      native.name == owner.resourceIdentifier && native.timestamps != nil),
              native.labels.count == Set(native.labels.map(\.key)).count,
              RuntimeManagedResourceIdentity.labelsMatch(Dictionary(uniqueKeysWithValues: native.labels.map { ($0.key, $0.value) }),
                  identity: identity, resourceIdentifier: owner.resourceIdentifier) else { throw ClusterAssignmentStateError.staleAssignment }
        try Task.checkCancellation()
        try requireCurrent()
        let result = try await perform(adapter, native, .init(identity: identity,
            resourceIdentifier: owner.resourceIdentifier, ownership: native.ownership))
        try Task.checkCancellation()
        let after = try await passiveInventory(adapter, provider: provider)
        let currentOwners = try store.ownership.clusterContainers(projectUUID: target.projectUUID, nodeUUID: target.nodeUUID)
        guard let currentOwner = currentOwners.first(where: { $0.id == owner.id }),
              currentOwner.clusterPlacement == owner.clusterPlacement, currentOwner.serviceName == owner.serviceName,
              currentOwner.identityVersion == owner.identityVersion, currentOwner.resourceIdentifier == owner.resourceIdentifier,
              currentOwner.fencingToken == owner.fencingToken,
              RuntimeProviderBinding.stableID(for: currentOwner.runtimeAdapter) == provider,
              try OwnershipAuthorityMetadata.decode(from: currentOwner.metadataJSONRedacted)?.deletionTimestamp == nil,
              let current = Self.ownedContainer(in: after, owner: currentOwner, provider: provider, promoted: nil,
                  authorizedFence: verifiedOwnership.fencingToken),
              current.ownership == native.ownership, ClusterNativeReplicaInstance(current) == instance else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        try requireCurrent()
        return result
    }

    func passiveInventory(_ adapter: any RuntimeAdapter, provider: RuntimeProviderID) async throws -> RuntimeInventory {
        let snapshot: RuntimeInventory
        switch provider {
        case .appleContainerization:
            guard let native = adapter as? AppleContainerizationRuntimeAdapter else { throw RuntimeInventoryError.invalidAuthority }
            let capability = try await native.capabilitySnapshot()
            guard capability.descriptor.providerID == provider else { throw RuntimeInventoryError.invalidAuthority }
            snapshot = try await native.passiveInventory(expectedCapabilitySHA256: capability.canonicalSHA256)
            guard snapshot.authority == .appleContainerizationRuntimeList else { throw RuntimeInventoryError.invalidAuthority }
        case .appleContainerCLI:
            snapshot = try await adapter.inventory()
            guard snapshot.authority.allowsAppleContainerCLIObservation(allowRecording: allowRecordingInventory) else {
                throw RuntimeInventoryError.invalidAuthority
            }
        default:
            throw RuntimeInventoryError.invalidAuthority
        }
        return snapshot
    }

    static func ownedContainer(
        in inventory: RuntimeInventory, owner: OwnershipRecord, provider: RuntimeProviderID,
        promoted: ClusterWorkerRolloutPreparationRepository.Candidate?, authorizedFence: String? = nil
    ) -> RuntimeInventoryContainer? {
        guard let project = owner.projectResourceUUID else { return nil }
        let evidence = RuntimeInventoryOwnershipEvidence(
            resourceUUID: owner.resourceUUID, projectUUID: project, resourceGeneration: owner.resourceGeneration,
            projectGeneration: owner.projectGeneration, providerID: provider,
            providerGeneration: owner.providerGeneration, fencingToken: authorizedFence ?? owner.fencingToken
        )
        let matches = inventory.containers.filter {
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
}
