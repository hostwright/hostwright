import Foundation
import HostwrightControlPlane
import HostwrightManifest
import HostwrightRuntime
import HostwrightState

extension LifecyclePlanNode {
    private static let stopInstanceCondition = "runtime-instance"
    private static let stopFenceCondition = "source-fence"

    fileprivate static func stopConditions(resource: String, witness: RuntimeStopWitness) -> [LifecyclePlanCondition] {
        [
            .init(kind: stopInstanceCondition, subject: resource, expectedValue: witness.runtimeInstanceID),
            .init(kind: stopFenceCondition, subject: resource, expectedValue: witness.sourceFencingToken),
        ]
    }

    package func supersededStopWitness() throws -> RuntimeStopWitness {
        guard action == .stop || action == .verify, compensation == nil, let resourceIdentifier,
              RuntimeManagedResourceIdentity.isCurrentIdentifier(resourceIdentifier) else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        func condition(_ kind: String) throws -> String {
            let values = preconditions.filter { $0.kind == kind }
            guard values.count == 1, let value = values.first, value.subject == resourceIdentifier else {
                throw ClusterAssignmentStateError.invalidBinding
            }
            return value.expectedValue
        }
        let witness = try RuntimeStopWitness(
            runtimeInstanceID: condition(Self.stopInstanceCondition), sourceFencingToken: condition(Self.stopFenceCondition)
        )
        guard witness.isValid else { throw ClusterAssignmentStateError.invalidBinding }
        return witness
    }
}

package enum ClusterSupersededStopPlan {
    package static func compile(
        source: ClusterAcceptedAssignment, replacement: ClusterAssignmentPlanningInput, ownerSource: ClusterAcceptedAssignment, sourcePlan: LifecyclePlan,
        owners: [OwnershipRecord], inventory: RuntimeInventory, capability: RuntimeCapabilitySnapshot, timeoutSeconds: Int,
        retainsLocalPlacements: Bool = false
    ) throws -> LifecyclePlan {
        let prior = source.binding
        let owned = ownerSource.binding
        guard replacement.projectUUID == prior.projectUUID, replacement.nodeUUID == source.nodeUUID,
              replacement.controlNodeUUID == source.controlNodeUUID,
              replacement.generation > prior.generation, replacement.operationUUID != source.clusterOperationUUID,
              replacement.fencingToken != prior.fencingToken, replacement.assignmentUUID != prior.assignmentUUID,
              replacement.inputs.canonicalManifest == source.inputs.canonicalManifest,
              owned.projectUUID == prior.projectUUID, owned.generation <= prior.generation,
              ownerSource.nodeUUID == source.nodeUUID, ownerSource.controlNodeUUID == source.controlNodeUUID,
              ownerSource.inputs.canonicalManifest == source.inputs.canonicalManifest,
              sourcePlan.command == .up, sourcePlan.planSHA256 == owned.nodePlanSHA256,
              sourcePlan.projectResourceUUID == prior.projectUUID.uuidString.lowercased(),
              sourcePlan.manifestSHA256 == prior.manifestSHA256, sourcePlan.providerID == .appleContainerization,
              sourcePlan.clusterScope?.nodeUUID == source.nodeUUID,
              sourcePlan.clusterScope?.assignmentGeneration == owned.generation,
              sourcePlan.clusterScope?.fencingToken == owned.fencingToken,
              sourcePlan.clusterScope?.operationUUID == ownerSource.clusterOperationUUID,
              sourcePlan.clusterScope?.placementMapSHA256 == owned.placementMapSHA256,
              capability.descriptor.providerID == sourcePlan.providerID, capability.canonicalSHA256 == sourcePlan.capabilitySHA256,
              inventory.authority == .appleContainerizationRuntimeList else { throw ClusterAssignmentStateError.invalidBinding }
        let manifest = try ManifestValidator.validated(source.inputs.canonicalManifest)
        let old = try placementMap(source.inputs, project: prior.projectUUID)
        let new = try placementMap(replacement.inputs, project: prior.projectUUID)
        let graph = try ClusterReplicaActionGraph(manifest: manifest, placements: old, controlNodeUUID: source.controlNodeUUID)
        let action: LifecyclePlanAction = retainsLocalPlacements ? .verify : .stop
        let targets: [ClusterReplicaPlacement]
        if retainsLocalPlacements {
            try new.validate(manifest: manifest, nodeUUID: source.nodeUUID, controlNodeUUID: source.controlNodeUUID)
            let local = old.replicas.filter { $0.nodeUUID == source.nodeUUID }
            guard !local.isEmpty, local == new.replicas.filter({ $0.nodeUUID == source.nodeUUID }) else {
                throw ClusterAssignmentStateError.invalidBinding
            }
            targets = local
        } else {
            targets = try old.supersededLocalReplicas(replacedBy: new, manifest: manifest, source: source.nodeUUID, control: source.controlNodeUUID)
        }
        let keys = Dictionary(uniqueKeysWithValues: targets.map { ($0, "\(action.rawValue)-\($0.placementID(projectUUID: prior.projectUUID))") })
        let dependents = Dictionary(grouping: graph.dependencies, by: \.prerequisite)
        let sourceFence = owned.fencingToken.uuidString.lowercased()
        let newFence = replacement.fencingToken.uuidString.lowercased()
        let byPlacement = Dictionary(grouping: owners) { $0.clusterPlacement?.placementID }
        let original = ownerSource == source ? Set(old.replicas) : Set(try placementMap(ownerSource.inputs, project: prior.projectUUID).replicas)

        let nodes = try targets.map { replica in
            guard original.contains(replica), let placementID = UUID(uuidString: replica.placementID(projectUUID: prior.projectUUID)),
                  let matches = byPlacement[placementID], matches.count == 1, let owner = matches.first,
                  owner.clusterPlacement?.nodeUUID == source.nodeUUID, owner.clusterPlacement?.epoch == replica.epoch,
                  owner.serviceName == replica.serviceName, let key = keys[replica],
                  owner.resourceType == "container", owner.identityVersion == RuntimeManagedResourceIdentity.currentVersion,
                  owner.projectID == sourcePlan.projectID, owner.projectResourceUUID == sourcePlan.projectResourceUUID,
                  owner.projectGeneration == sourcePlan.projectGeneration, owner.providerGeneration == sourcePlan.providerGeneration,
                  owner.fencingToken == sourceFence, RuntimeProviderBinding.stableID(for: owner.runtimeAdapter) == sourcePlan.providerID,
                  try OwnershipAuthorityMetadata.decode(from: owner.metadataJSONRedacted)?.deletionTimestamp == nil
            else { throw ClusterAssignmentStateError.invalidBinding }
            let identity = RuntimeServiceIdentity(
                projectName: sourcePlan.projectName, serviceName: replica.serviceName,
                instanceName: replica.replicaIndex == 0 ? nil : "replica-\(replica.replicaIndex)"
            )
            let candidates = inventory.containers.filter {
                $0.name == owner.resourceIdentifier || $0.ownership?.resourceUUID == owner.resourceUUID
            }
            let expected = RuntimeInventoryOwnershipEvidence(
                resourceUUID: owner.resourceUUID, projectUUID: sourcePlan.projectResourceUUID,
                resourceGeneration: owner.resourceGeneration, projectGeneration: owner.projectGeneration,
                providerID: sourcePlan.providerID, providerGeneration: owner.providerGeneration, fencingToken: sourceFence
            )
            guard candidates.count == 1, let native = candidates.first, native.name == owner.resourceIdentifier,
                  native.ownership == expected, [.running, .stopped, .exited, .created].contains(native.lifecycle),
                  RuntimeManagedResourceIdentity.labelsMatch(
                      Dictionary(uniqueKeysWithValues: native.labels.map { ($0.key, $0.value) }),
                      identity: identity, resourceIdentifier: owner.resourceIdentifier
                  ) else { throw ClusterAssignmentStateError.invalidBinding }
            let witness = RuntimeStopWitness(runtimeInstanceID: native.runtimeID, sourceFencingToken: sourceFence)
            return try LifecyclePlanNode(
                key: key, action: action, serviceName: identity.displayName, resourceIdentifier: owner.resourceIdentifier,
                resourceUUID: owner.resourceUUID, resourceGeneration: owner.resourceGeneration, fencingToken: newFence,
                dependencies: retainsLocalPlacements ? [] : dependents[replica, default: []].compactMap { keys[$0.dependent] },
                preconditions: LifecyclePlanNode.stopConditions(resource: owner.resourceIdentifier, witness: witness),
                postconditions: [.init(kind: retainsLocalPlacements ? "retained-instance" : "stopped-instance",
                                       subject: owner.resourceIdentifier, expectedValue: native.runtimeID)],
                timeoutSeconds: timeoutSeconds, clusterPlacement: owner.clusterPlacement
            )
        }
        let scope = ClusterLifecyclePlanScope(
            nodeUUID: source.nodeUUID, assignmentGeneration: replacement.generation,
            placementMapSHA256: replacement.inputs.placementMapSHA256, fencingToken: replacement.fencingToken,
            operationUUID: replacement.operationUUID, remoteGates: [],
            supersededStop: .init(assignmentUUID: replacement.assignmentUUID, predecessor: prior.assignmentUUID,
                                  predecessorOperation: source.clusterOperationUUID, predecessorFence: prior.fencingToken,
                                  retainedOwnershipFence: ownerSource == source ? nil : owned.fencingToken,
                                  retainsLocalPlacements: retainsLocalPlacements)
        )
        return try LifecyclePlan(
            command: .stop, projectID: sourcePlan.projectID, projectName: sourcePlan.projectName,
            projectResourceUUID: sourcePlan.projectResourceUUID, projectGeneration: sourcePlan.projectGeneration,
            providerID: sourcePlan.providerID, providerGeneration: sourcePlan.providerGeneration,
            manifestSHA256: sourcePlan.manifestSHA256, observationSHA256: inventory.semanticSHA256,
            capabilitySHA256: capability.canonicalSHA256, nodes: nodes, clusterScope: scope
        )
    }

    package static func placementMap(_ inputs: ClusterAssignmentRecoveryInputs, project: UUID) throws -> ClusterPlacementMap {
        let map = try JSONDecoder().decode(ClusterPlacementMap.self, from: Data(inputs.canonicalPlacementMapJSON.utf8))
        guard map.projectUUID == project, String(decoding: try ControlPlaneCanonicalJSON.encode(map), as: UTF8.self) == inputs.canonicalPlacementMapJSON
        else { throw ClusterAssignmentStateError.invalidBinding }
        return map
    }
}
