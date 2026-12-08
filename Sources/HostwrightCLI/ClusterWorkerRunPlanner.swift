import Foundation
import HostwrightControlPlane
import HostwrightCore
import HostwrightManifest
import HostwrightReconciler
import HostwrightRuntime
import HostwrightState

package struct ClusterWorkerRunPlanner: Sendable {
    private let store: SQLiteStateStore
    private let runtime: AppleContainerizationRuntimeAdapter

    package init(store: SQLiteStateStore, runtime: AppleContainerizationRuntimeAdapter) {
        self.store = store
        self.runtime = runtime
    }

    package func preview(
        operation: UUID, base: UUID, assignment: ClusterAssignmentBinding, service: String, timeoutSeconds: Int,
        authority: ClusterWorkerAssignmentAuthority, requireLink: @escaping @Sendable () throws -> Void
    ) async throws -> LifecyclePlan {
        try requireLink()
        let assignments = ClusterWorkerAssignmentJournal(store: store)
        return try await assignments.withCurrent(assignment, operationUUID: base, authority: authority) { current in
            try await preview(operation: operation, assignment: current, service: service, timeoutSeconds: timeoutSeconds) {
                try requireLink()
                try assignments.requireCurrent(current, authority: authority)
            }
        }
    }

    package func previewControl(
        operation: UUID, base: UUID, assignment: ClusterAssignmentBinding, service: String, timeoutSeconds: Int,
        authority: ClusterWorkerRemovalAuthority, manifestPath: String, authorize: @escaping @Sendable () throws -> Void
    ) async throws -> LifecyclePlan {
        try authorize()
        let control = ClusterControlRunJournal(store: store)
        let current = try control.localAssignment(assignment, operation: base, authority: authority, manifestPath: manifestPath)
        return try await preview(operation: operation, assignment: current, service: service, timeoutSeconds: timeoutSeconds) {
            try authorize()
            guard try control.localAssignment(assignment, operation: base, authority: authority, manifestPath: manifestPath) == current else {
                throw ClusterAssignmentStateError.staleAssignment
            }
        }
    }

    package func previewFresh(
        operation: UUID, base: UUID, binding: ClusterAssignmentBinding, canonicalManifest: String, service: String,
        timeoutSeconds: Int, authority: ClusterWorkerAssignmentAuthority, requireLink: @escaping @Sendable () throws -> Void
    ) async throws -> LifecyclePlan {
        try await previewFresh(operation: operation, base: base, binding: binding, canonicalManifest: canonicalManifest,
            service: service, timeoutSeconds: timeoutSeconds, node: authority.nodeUUID) {
            try requireLink()
            try authority.requireFreshRunProject(binding.projectUUID, store: store)
        }
    }

    package func previewFreshControl(
        operation: UUID, base: UUID, binding: ClusterAssignmentBinding, canonicalManifest: String, service: String,
        timeoutSeconds: Int, authority: ClusterWorkerRemovalAuthority, authorize: @escaping @Sendable () throws -> Void
    ) async throws -> LifecyclePlan {
        try await previewFresh(operation: operation, base: base, binding: binding, canonicalManifest: canonicalManifest,
            service: service, timeoutSeconds: timeoutSeconds, node: authority.controlNodeUUID) {
            try authorize()
            try ClusterControlRunJournal(store: store).requireFreshRunProject(binding.projectUUID, authority: authority)
        }
    }

    private func previewFresh(
        operation: UUID, base: UUID, binding: ClusterAssignmentBinding, canonicalManifest: String, service: String,
        timeoutSeconds: Int, node: UUID, requireFresh: () throws -> Void
    ) async throws -> LifecyclePlan {
        try requireFresh()
        let template = try Self.freshTemplate(operation: operation, binding: binding, canonicalManifest: canonicalManifest,
                                              service: service, node: node)
        let capability = try await runtime.capabilitySnapshot()
        let localImage = try await runtime.localImageEvidence(for: template.image)
        let lock = try RuntimeImageDigestLock.resolve(requestedReference: template.image, evidence: localImage,
            providerID: .appleContainerization, capabilitySHA256: capability.canonicalSHA256, nodeUUID: node)
        let (plan, desired) = try Self.makeFreshPlan(operation: operation, base: base, binding: binding,
            template: template, node: node, image: lock, timeoutSeconds: timeoutSeconds)
        try await requireAbsent(operation: operation, service: desired.identity, capability: capability.canonicalSHA256)
        try requireFresh()
        return plan
    }

    static func freshTemplate(
        operation: UUID, binding: ClusterAssignmentBinding, canonicalManifest: String, service: String, node: UUID
    ) throws -> DesiredRuntimeService {
        let manifest = try ManifestValidator.validated(canonicalManifest)
        guard let projectName = manifest.project, manifest.imageTrust == nil,
              try ManifestCanonicalEncoder.encode(manifest) == canonicalManifest,
              binding.generation == 1,
              let declared = manifest.services.first(where: { $0.name == service }), declared.dependsOn.isEmpty,
              declared.networks.isEmpty, declared.mounts.isEmpty, declared.volumes.isEmpty,
              declared.hostAccess.isEmpty, declared.publishedPorts.isEmpty, declared.publishedSockets.isEmpty else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        let projectID = "project-\(projectName)"
        let projectUUID = binding.projectUUID.uuidString.lowercased()
        let map = ClusterPlacementMap(projectUUID: binding.projectUUID, replicas: [
            .init(serviceName: service, replicaIndex: 0, nodeUUID: node, epoch: 1)
        ])
        let placement = try ControlPlaneCanonicalJSON.encode(map)
        guard projectUUID == HostwrightResourceUUID.legacy(kind: "project", identifier: projectID),
              lifecycleSHA256(Data(canonicalManifest.utf8)) == binding.manifestSHA256,
              lifecycleSHA256(placement) == binding.placementMapSHA256 else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        let identity = ClusterWorkerRunIntent.identity(operationUUID: operation, projectName: projectName, serviceName: service)
        let (_, template) = try ClusterWorkerRunSpecification.template(identity: identity, projectUUID: projectUUID, manifest: manifest)
        return template
    }

    static func makeFreshPlan(
        operation: UUID, base: UUID, binding: ClusterAssignmentBinding, template: DesiredRuntimeService,
        node: UUID, image: RuntimeImageDigestLock, timeoutSeconds: Int
    ) throws -> (LifecyclePlan, DesiredRuntimeService) {
        guard operation != base, ContainerizationHelperRunPayload.timeoutRange.contains(Int64(timeoutSeconds)),
              image.nodeUUID == node, image.providerID == .appleContainerization, image.requestedReference == template.image,
              image.architecture == template.platformArchitecture, image.operatingSystem == template.platformOperatingSystem else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        let identity = ClusterWorkerRunIntent.identity(operationUUID: operation, projectName: template.identity.projectName,
            serviceName: template.logicalServiceName)
        let desired = LifecycleImageLockBinder.withLock(template, lock: image, identity: identity, dependencies: [])
        try RuntimeCreateSubsetPolicy.validate(desired, providerID: .appleContainerization, clusterNodeUUID: node)
        let basis = try ControlPlaneCanonicalJSON.encode(binding)
        let basisDigest = lifecycleSHA256(Data("hostwright.cluster.run.fresh.v1\n\(base.uuidString.lowercased())\n".utf8) + basis)
        let projectName = template.identity.projectName
        let plan = try makePlan(operation: operation, binding: binding, node: node,
            projectID: "project-\(projectName)", projectName: projectName, projectGeneration: 1, providerGeneration: 1,
            capability: image.capabilitySHA256, basisDigest: basisDigest, service: desired, timeoutSeconds: timeoutSeconds)
        return (plan, desired)
    }

    private func preview(
        operation: UUID, assignment: ClusterAcceptedAssignment, service: String, timeoutSeconds: Int, requireCurrent: () throws -> Void
    ) async throws -> LifecyclePlan {
        guard operation != assignment.clusterOperationUUID, ContainerizationHelperRunPayload.timeoutRange.contains(Int64(timeoutSeconds)) else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        try requireCurrent()
        let prior = try basePlan(assignment)
        let identity = ClusterWorkerRunIntent.identity(operationUUID: operation, projectName: prior.projectName, serviceName: service)
        let (_, template) = try ClusterWorkerRunSpecification.template(identity: identity, projectUUID: prior.projectResourceUUID, assignment: assignment)
        let capability = try await runtime.capabilitySnapshot()
        guard capability.canonicalSHA256 == prior.capabilitySHA256 else { throw ClusterAssignmentStateError.staleAssignment }
        let localImage = try await runtime.localImageEvidence(for: template.image)
        let lock = try RuntimeImageDigestLock.resolve(requestedReference: template.image, evidence: localImage,
            providerID: prior.providerID, capabilitySHA256: capability.canonicalSHA256, nodeUUID: assignment.nodeUUID)
        let desired = try ClusterWorkerRunSpecification.service(identity: identity, projectUUID: prior.projectResourceUUID,
            assignment: assignment, image: lock, store: store)
        try RuntimeCreateSubsetPolicy.validate(desired, providerID: prior.providerID, clusterNodeUUID: assignment.nodeUUID)
        try await requireAbsent(operation: operation, service: identity, capability: capability.canonicalSHA256)
        try requireCurrent()
        guard try basePlan(assignment) == prior else { throw ClusterAssignmentStateError.staleAssignment }
        return try Self.makePlan(operation: operation, assignment: assignment, prior: prior, service: desired, timeoutSeconds: timeoutSeconds)
    }

    private func requireAbsent(operation: UUID, service identity: RuntimeServiceIdentity, capability: String) async throws {
        let inventory = try await runtime.passiveInventory(expectedCapabilitySHA256: capability)
        let resource = ClusterWorkerRunIntent.resourceUUID(operationUUID: operation)
        guard inventory.authority == .appleContainerizationRuntimeList, !inventory.containers.contains(where: {
            $0.name == identity.managedResourceIdentifier || $0.ownership?.resourceUUID == resource || $0.runtimeID == resource
        }) else { throw ClusterAssignmentStateError.conflictingReplay }
    }

    static func makePlan(
        operation: UUID, assignment: ClusterAcceptedAssignment, prior: LifecyclePlan, service: DesiredRuntimeService, timeoutSeconds: Int
    ) throws -> LifecyclePlan {
        try makePlan(operation: operation, binding: assignment.binding, node: assignment.nodeUUID, projectID: prior.projectID,
            projectName: prior.projectName,
            projectGeneration: prior.projectGeneration, providerGeneration: prior.providerGeneration, capability: prior.capabilitySHA256,
            basisDigest: prior.planSHA256, service: service, timeoutSeconds: timeoutSeconds)
    }

    private static func makePlan(
        operation: UUID, binding: ClusterAssignmentBinding, node: UUID, projectID: String, projectName: String, projectGeneration: Int,
        providerGeneration: Int, capability: String, basisDigest: String, service: DesiredRuntimeService, timeoutSeconds: Int
    ) throws -> LifecyclePlan {
        let resource = ClusterWorkerRunIntent.resourceUUID(operationUUID: operation)
        let fence = ClusterWorkerRunIntent.fencingToken(operationUUID: operation)
        guard let placementUUID = UUID(uuidString: resource), let fenceUUID = UUID(uuidString: fence),
              service.identity == ClusterWorkerRunIntent.identity(operationUUID: operation, projectName: projectName,
                  serviceName: service.logicalServiceName) else { throw ClusterAssignmentStateError.invalidBinding }
        let placement = try ClusterOwnershipPlacement(nodeUUID: node, placementID: placementUUID, epoch: binding.generation)
        let identifier = service.identity.managedResourceIdentifier
        let desired = try LifecycleRevisionCodec.redactedDesiredJSON(for: service)
        let create = try LifecyclePlanNode(key: "create-one-off", action: .create, serviceName: service.identity.displayName,
            resourceIdentifier: identifier, resourceUUID: resource, resourceGeneration: 1, fencingToken: fence,
            postconditions: [.init(kind: "resource-present", subject: identifier, expectedValue: "true")], timeoutSeconds: timeoutSeconds,
            desiredSpecificationJSONRedacted: desired, clusterPlacement: placement)
        let start = try LifecyclePlanNode(key: "start-one-off", action: .start, serviceName: service.identity.displayName,
            resourceIdentifier: identifier, resourceUUID: resource, resourceGeneration: 1, fencingToken: fence,
            dependencies: [create.key], postconditions: [.init(kind: "lifecycle", subject: identifier, expectedValue: "exited")],
            timeoutSeconds: timeoutSeconds, desiredSpecificationJSONRedacted: desired, clusterPlacement: placement)
        let scope = ClusterLifecyclePlanScope(nodeUUID: node, assignmentGeneration: binding.generation,
            placementMapSHA256: binding.placementMapSHA256, fencingToken: fenceUUID, operationUUID: operation, remoteGates: [])
        let evidence = lifecycleSHA256(Data("hostwright.cluster.run.absence.v1\n\(basisDigest)\n\(resource)\n\(identifier)".utf8))
        return try LifecyclePlan(command: .run, projectID: projectID, projectName: projectName,
            projectResourceUUID: binding.projectUUID.uuidString.lowercased(), projectGeneration: projectGeneration, providerID: .appleContainerization,
            providerGeneration: providerGeneration, manifestSHA256: binding.manifestSHA256, observationSHA256: evidence,
            capabilitySHA256: capability, nodes: [create, start], clusterScope: scope)
    }

    func basePlan(_ assignment: ClusterAcceptedAssignment) throws -> LifecyclePlan {
        let binding = assignment.binding
        guard let group = try store.operationGroups.latest(groupIdempotencyKey: binding.nodePlanSHA256),
              group.operationID == assignment.clusterOperationUUID.uuidString.lowercased(), group.planHash == binding.nodePlanSHA256,
              group.fencingToken == binding.fencingToken.uuidString.lowercased(), group.status == .succeeded, group.checkpoint == "verified",
              group.lockOwner == nil, group.lockExpiresAt == nil else { throw ClusterAssignmentStateError.staleAssignment }
        let plan = try LifecyclePersistedIntentCodec.decode(group.intentJSONRedacted)
        guard plan.planSHA256 == binding.nodePlanSHA256, plan.providerID == .appleContainerization,
              plan.projectResourceUUID == binding.projectUUID.uuidString.lowercased(), plan.manifestSHA256 == binding.manifestSHA256,
              plan.clusterScope?.nodeUUID == assignment.nodeUUID, plan.clusterScope?.operationUUID == assignment.clusterOperationUUID,
              plan.command == .up || plan.command == .start else { throw ClusterAssignmentStateError.staleAssignment }
        return plan
    }
}
