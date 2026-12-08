import Foundation
import HostwrightManifest
import HostwrightRuntime
import HostwrightState

extension ClusterAssignedReadinessCollection {
    package struct VerifiedServiceEndpoint: Sendable {
        package let assignment: ClusterAcceptedAssignment
        package let owner: OwnershipRecord
        package let native: RuntimeInventoryContainer
        package let inventory: RuntimeInventory
        package let requiresReadiness: Bool
    }

    package func serviceEndpoint(
        _ target: ClusterDependencyTarget, binding: ClusterAssignmentBinding, operationUUID: UUID, sourceNodeUUID: UUID,
        serviceName: String, port: UInt16, authority: ClusterWorkerAssignmentAuthority
    ) async throws -> VerifiedServiceEndpoint {
        let journal = ClusterWorkerAssignmentJournal(store: store)
        return try await journal.withCurrent(binding, operationUUID: operationUUID, authority: authority) { assignment in
            try await serviceEndpoint(target, assignment: assignment, sourceNodeUUID: sourceNodeUUID, serviceName: serviceName, port: port) {
                try await sampleWorkerReplicas([target], assignment: assignment, journal: journal, authority: authority)
            } requireCurrent: {
                try journal.requireCurrent(assignment, authority: authority)
            }
        }
    }

    package func controlServiceEndpoint(
        _ target: ClusterDependencyTarget, expected: ClusterInitialUpJournal.ProjectStatus, sourceNodeUUID: UUID,
        serviceName: String, port: UInt16, authority: ClusterWorkerRemovalAuthority, authorize: @Sendable () throws -> Void
    ) async throws -> VerifiedServiceEndpoint {
        guard expected.operationKind == "up", target.nodeUUID == authority.controlNodeUUID,
              let selected = expected.nodes[target.nodeUUID], selected.outcome == .executed,
              expected.nodes[sourceNodeUUID]?.outcome == .executed else { throw ClusterAssignmentStateError.invalidAuthority }
        let journal = ClusterInitialUpJournal(store: store)
        let assignment = try journal.requireControlAssignment(binding: selected.binding, operation: selected.operation, authority: authority)
        return try await serviceEndpoint(target, assignment: assignment, sourceNodeUUID: sourceNodeUUID, serviceName: serviceName, port: port) {
            try await sampleControlReplicas([target], expected: expected, authority: authority, authorize: authorize)
        } requireCurrent: {
            try authorize()
            guard try journal.projectStatus(project: target.projectUUID, authority: authority) == expected,
                  try journal.requireControlAssignment(binding: selected.binding, operation: selected.operation, authority: authority) == assignment else {
                throw ClusterAssignmentStateError.staleAssignment
            }
        }
    }

    private func serviceEndpoint(
        _ target: ClusterDependencyTarget, assignment: ClusterAcceptedAssignment, sourceNodeUUID: UUID,
        serviceName: String, port: UInt16, observe: () async throws -> [ReplicaSample], requireCurrent: () throws -> Void
    ) async throws -> VerifiedServiceEndpoint {
        try requireCurrent()
        let placement = try ClusterSupersededStopPlan.placementMap(assignment.inputs, project: target.projectUUID)
        let manifest = try ManifestValidator.validated(assignment.inputs.canonicalManifest)
        guard sourceNodeUUID != assignment.nodeUUID, target.nodeUUID == assignment.nodeUUID,
              port > 0, let projectName = manifest.project, let replica = placement.replicas.first(where: {
            $0.nodeUUID == target.nodeUUID && $0.epoch == target.placementEpoch
                && $0.placementID(projectUUID: target.projectUUID) == target.placementID.uuidString.lowercased()
        }), replica.serviceName == serviceName, let service = manifest.services.first(where: { $0.name == serviceName }),
              ClusterGatewayPlacementValidation.permitsServiceStream(service: service, port: port, manifest: manifest,
                placement: placement, source: sourceNodeUUID, control: assignment.controlNodeUUID) else {
            throw ClusterAssignmentStateError.invalidAuthority
        }
        let samples = try await observe()
        guard let sample = samples.first, let observed = sample.observation.observation, observed.lifecycle == .running,
              let instance = sample.instance else { throw ClusterAssignmentStateError.staleAssignment }
        let owners = try store.ownership.clusterContainers(projectUUID: target.projectUUID, nodeUUID: target.nodeUUID).filter {
            $0.clusterPlacement?.placementID == target.placementID && $0.clusterPlacement?.epoch == target.placementEpoch
                && $0.serviceName == serviceName && UUID(uuidString: $0.resourceUUID) == observed.resourceUUID
        }
        guard owners.count == 1, let owner = owners.first, let provider = RuntimeProviderBinding.stableID(for: owner.runtimeAdapter),
              try OwnershipAuthorityMetadata.decode(from: owner.metadataJSONRedacted)?.deletionTimestamp == nil else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        let inventory = try await passiveInventory(runtime(provider), provider: provider)
        let identity = RuntimeServiceIdentity(projectName: projectName, serviceName: serviceName,
            instanceName: replica.replicaIndex == 0 ? nil : "replica-\(replica.replicaIndex)")
        guard let native = Self.ownedContainer(in: inventory, owner: owner, provider: provider, promoted: nil),
              ClusterNativeReplicaInstance(native) == instance, native.lifecycle == .running, native.health.state != .unhealthy,
              service.health == nil || native.health.state == .healthy,
              native.labels.count == Set(native.labels.map(\.key)).count,
              RuntimeManagedResourceIdentity.labelsMatch(Dictionary(uniqueKeysWithValues: native.labels.map { ($0.key, $0.value) }),
                  identity: identity, resourceIdentifier: owner.resourceIdentifier) else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        try Task.checkCancellation()
        try requireCurrent()
        return .init(assignment: assignment, owner: owner, native: native, inventory: inventory,
            requiresReadiness: service.probes.startup != nil || service.probes.readiness != nil)
    }
}
