import Foundation
import HostwrightCore
import HostwrightManifest
import HostwrightReconciler
import HostwrightRuntime
import HostwrightState

struct ClusterWorkerStopEffects: LifecycleSagaEffects, LifecycleSagaContextValidating, LifecycleSagaFinalizing {
    private struct Match {
        let owner: OwnershipRecord
        let container: RuntimeInventoryContainer
        let identity: RuntimeServiceIdentity
    }

    let store: SQLiteStateStore
    let runtime: any RuntimeAdapter
    let assignment: ClusterAcceptedAssignment
    let source: ClusterAcceptedAssignment
    let requireCurrent: @Sendable () throws -> Void

    static func inventory(
        from runtime: any RuntimeAdapter, expectedCapabilitySHA256: String, retainsLocalPlacements: Bool
    ) async throws -> RuntimeInventory {
        guard retainsLocalPlacements else { return try await runtime.inventory() }
        guard let native = runtime as? AppleContainerizationRuntimeAdapter else { throw ClusterAssignmentStateError.invalidAuthority }
        return try await native.passiveInventory(expectedCapabilitySHA256: expectedCapabilitySHA256)
    }

    func validate(plan: LifecyclePlan, node: LifecyclePlanNode, expectedFencingToken: String) async -> LifecycleSagaValidation {
        let capability = try? await runtime.capabilitySnapshot()
        let owned = try? await read(node, plan: plan)
        return .init(
            providerID: capability?.descriptor.providerID ?? plan.providerID, providerGeneration: plan.providerGeneration,
            capabilitySHA256: capability?.canonicalSHA256 ?? "", projectResourceUUID: plan.projectResourceUUID,
            projectGeneration: plan.projectGeneration, fencingToken: expectedFencingToken,
            ownershipVerified: owned != nil && node.fencingToken == expectedFencingToken
        )
    }

    func apply(node: LifecyclePlanNode, context: LifecycleSagaContext) async -> LifecycleSagaApplyOutcome {
        do {
            let target = try await read(node, plan: context.plan)
            if node.action == .verify || target.container.lifecycle != .running { return .accepted }
            let witness = try node.supersededStopWitness()
            let enclosing = RuntimeActivationAuthority.validator
            try await RuntimeActivationAuthority.$validator.withValue({
                try enclosing?()
                try requireCurrent()
            }) {
                try RuntimeActivationAuthority.validate()
                _ = try await runtime.execute(
                    PlannedRuntimeAction(kind: .stop, identity: target.identity, resourceIdentifier: target.owner.resourceIdentifier,
                                         isDestructive: true, stopWitness: witness, summary: "Stop the exact superseded worker instance."),
                    confirmation: RuntimeMutationConfirmation(
                        confirmed: true, reason: "Confirmed newer worker assignment", planHash: context.plan.planSHA256,
                        manifestHash: context.plan.manifestSHA256,
                        context: RuntimeMutationContext(
                            providerID: context.plan.providerID, capabilitySHA256: context.plan.capabilitySHA256,
                            operationID: context.operationID, resourceUUID: node.resourceUUID, resourceGeneration: node.resourceGeneration,
                            projectResourceUUID: context.plan.projectResourceUUID, projectGeneration: context.plan.projectGeneration,
                            providerGeneration: context.plan.providerGeneration, fencingToken: context.fencingToken,
                            clusterNodeUUID: assignment.nodeUUID
                        )
                    )
                )
            }
            return .accepted
        } catch {
            return .failed(failure(context, "The exact superseded instance could not be stopped."))
        }
    }

    func observe(node: LifecyclePlanNode, context: LifecycleSagaContext) async -> LifecycleSagaObservation {
        guard let target = try? await read(node, plan: context.plan) else {
            return .ambiguous(.init(summaryRedacted: "The confirmed source instance could not be verified."))
        }
        if node.action == .verify { return .satisfied(.init(summaryRedacted: "The retained instance still matches its original ownership.")) }
        if target.container.lifecycle == .running {
            return .noEffect(.init(summaryRedacted: "The confirmed source instance still runs."))
        }
        return .satisfied(.init(summaryRedacted: "The exact source instance is inactive."))
    }

    func compensate(
        compensation: LifecycleCompensation, node: LifecyclePlanNode, context: LifecycleSagaContext
    ) async -> LifecycleSagaCompensationOutcome {
        .failed(failure(context, "A superseded instance cannot be restarted by stop compensation."))
    }

    func finalize(context: LifecycleSagaContext) async throws {
        try await verifyStopped(context.plan)
    }

    func verifyStopped(_ plan: LifecyclePlan) async throws {
        guard let stop = plan.clusterScope?.supersededStop, stop.assignmentUUID == assignment.binding.assignmentUUID,
              stop.predecessor == source.binding.assignmentUUID else { throw ClusterAssignmentStateError.staleAssignment }
        let inventory = try await Self.inventory(from: runtime, expectedCapabilitySHA256: plan.capabilitySHA256,
                                                 retainsLocalPlacements: stop.retainsLocalPlacements == true)
        try requireCurrent()
        let owners = try store.ownership.clusterContainers(projectUUID: assignment.binding.projectUUID, nodeUUID: assignment.nodeUUID)
        if stop.retainsLocalPlacements != true {
            try requireDeparturesInactive(plan: plan, inventory: inventory, owners: owners)
        }
        let targets = try plan.nodes.compactMap { node -> Match? in
            let target = try match(node, plan: plan, inventory: inventory, owners: owners)
            if node.action == .verify { return nil }
            guard target.container.lifecycle != .running else { throw ClusterAssignmentStateError.staleAssignment }
            return target
        }
        let fence = assignment.binding.fencingToken.uuidString.lowercased()
        for target in targets where target.container.ownership?.fencingToken == fence && target.owner.fencingToken != fence {
            try requireCurrent()
            guard try store.ownership.advanceFencingToken(
                resourceIdentifier: target.owner.resourceIdentifier, runtimeAdapter: target.owner.runtimeAdapter,
                expectedResourceUUID: target.owner.resourceUUID, expectedFencingToken: target.owner.fencingToken,
                newFencingToken: fence, observedAt: ISO8601DateFormatter().string(from: Date())
            ) != nil else { throw ClusterAssignmentStateError.staleAssignment }
        }
        try requireCurrent()
    }

    private func requireDeparturesInactive(
        plan: LifecyclePlan, inventory: RuntimeInventory, owners: [OwnershipRecord]
    ) throws {
        guard inventory.authority == .appleContainerizationRuntimeList else { throw ClusterAssignmentStateError.staleAssignment }
        let project = source.binding.projectUUID
        let manifest = try ManifestValidator.validated(source.inputs.canonicalManifest)
        let before = try ClusterSupersededStopPlan.placementMap(source.inputs, project: project)
        let after = try ClusterSupersededStopPlan.placementMap(assignment.inputs, project: project)
        let departing = try before.supersededLocalReplicas(
            replacedBy: after, manifest: manifest, source: source.nodeUUID, control: source.controlNodeUUID
        )
        let placementIDs = Set(departing.map { $0.placementID(projectUUID: project) })
        let recorded = owners.filter {
            $0.clusterPlacement.map { placementIDs.contains($0.placementID.uuidString.lowercased()) } ?? false
        }
        let resourceIDs = placementIDs.union(recorded.map(\.resourceUUID))
        let names = Set(recorded.map(\.resourceIdentifier)).union(departing.map { replica in
            RuntimeManagedResourceIdentity.resourceIdentifier(for: RuntimeServiceIdentity(
                projectName: plan.projectName, serviceName: replica.serviceName,
                instanceName: replica.replicaIndex == 0 ? nil : "replica-\(replica.replicaIndex)"
            ))
        })
        let inactive: Set<RuntimeInventoryLifecycleState> = [.created, .exited, .stopped]
        guard !inventory.containers.contains(where: { container in
            let isDeparting = names.contains(container.name) || names.contains(container.runtimeID)
                || container.ownership.map { resourceIDs.contains($0.resourceUUID) } == true
            return isDeparting && !inactive.contains(container.lifecycle)
        }) else { throw ClusterAssignmentStateError.staleAssignment }
    }

    private func read(_ node: LifecyclePlanNode, plan: LifecyclePlan) async throws -> Match {
        try requireCurrent()
        let inventory = try await Self.inventory(from: runtime, expectedCapabilitySHA256: plan.capabilitySHA256,
                                                 retainsLocalPlacements: plan.clusterScope?.supersededStop?.retainsLocalPlacements == true)
        try requireCurrent()
        let owners = try store.ownership.clusterContainers(projectUUID: assignment.binding.projectUUID, nodeUUID: assignment.nodeUUID)
        return try match(node, plan: plan, inventory: inventory, owners: owners)
    }

    private func match(
        _ node: LifecyclePlanNode, plan: LifecyclePlan, inventory: RuntimeInventory, owners: [OwnershipRecord]
    ) throws -> Match {
        let witness = try node.supersededStopWitness()
        let fences = node.action == .verify ? [witness.sourceFencingToken] : [witness.sourceFencingToken, node.fencingToken]
        let records = owners.filter { $0.resourceIdentifier == node.resourceIdentifier || $0.resourceUUID == node.resourceUUID }
        let natives = inventory.containers.filter { $0.name == node.resourceIdentifier || $0.ownership?.resourceUUID == node.resourceUUID }
        guard inventory.authority == .appleContainerizationRuntimeList, plan.providerID == .appleContainerization,
              let stop = plan.clusterScope?.supersededStop, stop.assignmentUUID == assignment.binding.assignmentUUID,
              node.clusterPlacement?.nodeUUID == assignment.nodeUUID, node.fencingToken == assignment.binding.fencingToken.uuidString.lowercased(),
              records.count == 1, let owner = records.first, owner.resourceIdentifier == node.resourceIdentifier,
              owner.resourceUUID == node.resourceUUID, owner.resourceGeneration == node.resourceGeneration, owner.clusterPlacement == node.clusterPlacement,
              owner.projectID == plan.projectID, owner.projectResourceUUID == plan.projectResourceUUID,
              owner.projectGeneration == plan.projectGeneration, owner.providerGeneration == plan.providerGeneration,
              owner.identityVersion == RuntimeManagedResourceIdentity.currentVersion, fences.contains(owner.fencingToken),
              RuntimeProviderBinding.stableID(for: owner.runtimeAdapter) == plan.providerID,
              try OwnershipAuthorityMetadata.decode(from: owner.metadataJSONRedacted)?.deletionTimestamp == nil,
              natives.count == 1, let container = natives.first, container.name == owner.resourceIdentifier,
              let evidence = container.ownership, evidence.resourceUUID == node.resourceUUID,
              evidence.resourceGeneration == node.resourceGeneration, evidence.projectUUID == plan.projectResourceUUID,
              evidence.projectGeneration == plan.projectGeneration, evidence.providerID == plan.providerID,
              evidence.providerGeneration == plan.providerGeneration, fences.contains(evidence.fencingToken),
              container.runtimeID == witness.runtimeInstanceID, [.running, .created, .stopped, .exited].contains(container.lifecycle)
        else { throw ClusterAssignmentStateError.staleAssignment }

        let labels = Dictionary(uniqueKeysWithValues: container.labels.map { ($0.key, $0.value) })
        guard let identity = RuntimeManagedResourceIdentity.identity(from: labels), identity.displayName == node.serviceName,
              identity.projectName == plan.projectName,
              RuntimeManagedResourceIdentity.labelsMatch(labels, identity: identity, resourceIdentifier: owner.resourceIdentifier)
        else { throw ClusterAssignmentStateError.staleAssignment }
        return Match(owner: owner, container: container, identity: identity)
    }

    private func failure(_ context: LifecycleSagaContext, _ diagnostic: String) -> RuntimeNormalizedFailure {
        RuntimeNormalizedFailure(
            category: .fencingConflict, retryDisposition: .safeAfterObservation, recoveryDisposition: .reobserve,
            providerID: context.plan.providerID.rawValue, providerVersion: HostwrightIdentity.version, operationID: context.operationID,
            diagnostic: diagnostic, guidance: "Check the active worker assignment and the exact native instance."
        )
    }
}
