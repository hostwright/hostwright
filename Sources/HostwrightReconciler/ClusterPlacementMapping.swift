import Foundation
import HostwrightCore
import HostwrightManifest
import HostwrightRuntime
import HostwrightScheduler
import HostwrightState

public struct ClusterReplicaPlacement: Codable, Equatable, Hashable, Sendable {
    public let serviceName: String
    public let replicaIndex: Int
    public let nodeUUID: UUID
    public let epoch: Int64

    public init(serviceName: String, replicaIndex: Int, nodeUUID: UUID, epoch: Int64) {
        self.serviceName = serviceName
        self.replicaIndex = replicaIndex
        self.nodeUUID = nodeUUID
        self.epoch = epoch
    }

    public func placementID(projectUUID: UUID) -> String {
        ClusterOwnershipPlacement.identifier(
            projectUUID: projectUUID, service: serviceName, replicaIndex: replicaIndex, nodeUUID: nodeUUID, epoch: epoch
        )
    }
}

public struct ClusterPlacementMap: Codable, Equatable, Sendable {
    package struct NodeMetadata: Codable, Equatable, Sendable {
        package let nodeUUID: UUID
        package let labels: [String: String]
        package let taints: [NodeTaint]

        package init(_ node: NodePlacementSnapshot) {
            self.init(nodeUUID: node.resources.nodeID, labels: node.labels, taints: node.taints)
        }

        package init(nodeUUID: UUID, labels: [String: String], taints: [NodeTaint]) {
            self.nodeUUID = nodeUUID
            self.labels = labels
            self.taints = taints
        }
    }

    public let projectUUID: UUID
    public let replicas: [ClusterReplicaPlacement]
    package let nodeMetadata: [NodeMetadata]?

    public init(projectUUID: UUID, replicas: [ClusterReplicaPlacement]) {
        self.init(projectUUID: projectUUID, replicas: replicas, nodeMetadata: nil)
    }

    package init(projectUUID: UUID, replicas: [ClusterReplicaPlacement], nodeMetadata: [NodeMetadata]?) {
        self.projectUUID = projectUUID
        self.replicas = replicas.sorted {
            if $0.serviceName != $1.serviceName { return $0.serviceName < $1.serviceName }
            return $0.replicaIndex < $1.replicaIndex
        }
        self.nodeMetadata = nodeMetadata?.sorted { $0.nodeUUID.uuidString < $1.nodeUUID.uuidString }
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        var encoded = try fields.nestedUnkeyedContainer(forKey: .replicas)
        let limit = SchedulerEngineLimits.absoluteMaxWorkloadCount
        guard (encoded.count ?? 0) <= limit else { throw ClusterPlacementError.invalidPlacementID }
        var replicas: [ClusterReplicaPlacement] = []
        while !encoded.isAtEnd {
            guard replicas.count < limit else { throw ClusterPlacementError.invalidPlacementID }
            let replica = try encoded.decode(ClusterReplicaPlacement.self)
            guard replica.replicaIndex >= 0, replica.epoch > 0,
                  replica.serviceName.wholeMatch(of: /[a-z0-9][a-z0-9-]{0,62}/) != nil else {
                throw ClusterPlacementError.invalidPlacementID
            }
            replicas.append(replica)
        }
        var metadata: [NodeMetadata]?
        if fields.contains(.nodeMetadata) {
            var encodedMetadata = try fields.nestedUnkeyedContainer(forKey: .nodeMetadata)
            let nodeLimit = ClusterPlanCommitment.maximumNodes
            guard (encodedMetadata.count ?? 0) <= nodeLimit else { throw ClusterPlacementError.invalidPlacementID }
            var records: [NodeMetadata] = []
            while !encodedMetadata.isAtEnd {
                guard records.count < nodeLimit else { throw ClusterPlacementError.invalidPlacementID }
                let record = try encodedMetadata.decode(NodeMetadata.self)
                try SchedulerCanonicalization.labels(record.labels, field: "cluster-placement-node-labels")
                records.append(record)
            }
            let roster = Set(records.map(\.nodeUUID))
            guard roster.count == records.count, roster == Set(replicas.map(\.nodeUUID)) else {
                throw ClusterPlacementError.invalidPlacementID
            }
            metadata = records
        }
        self.init(
            projectUUID: try fields.decode(UUID.self, forKey: .projectUUID),
            replicas: replicas, nodeMetadata: metadata
        )
    }

    func validate(manifest: HostwrightManifest, nodeUUID: UUID, controlNodeUUID: UUID?) throws {
        guard replicas.count <= SchedulerEngineLimits.absoluteMaxWorkloadCount else { throw ClusterPlacementError.invalidPlacementID }
        let services = Dictionary(grouping: manifest.services, by: \.name)
        let replicasByService = Dictionary(grouping: replicas, by: \.serviceName)
        if let unknownService = Set(replicasByService.keys).subtracting(services.keys).sorted().first {
            throw ClusterPlacementError.unknownService(unknownService)
        }
        for name in services.keys.sorted() {
            let definitions = services[name, default: []]
            guard definitions.count == 1, let definition = definitions.first, definition.replicas > 0 else {
                throw ClusterPlacementError.invalidManifestService(name)
            }
            let selected = replicasByService[name, default: []]
            guard selected.count == definition.replicas,
                  selected.enumerated().allSatisfy({ $0.offset == $0.element.replicaIndex }) else {
                throw ClusterPlacementError.invalidReplicaSet(name)
            }
            if let invalid = selected.first(where: { $0.epoch <= 0 }) {
                throw ClusterPlacementError.invalidPlacementEpoch(serviceName: name, replicaIndex: invalid.replicaIndex)
            }
            let hostFeatures = definition.clusterControlHostFeatures
            if !hostFeatures.isEmpty, selected.contains(where: { replica in
                if let controlNodeUUID { return replica.nodeUUID != controlNodeUUID }
                return replica.nodeUUID == nodeUUID
            }) {
                throw ClusterPlacementError.controlHostRequired(serviceName: name, capabilities: hostFeatures.map(\.rawValue))
            }
        }

        _ = try volumeBindings(for: manifest)
    }

    package func scaleDown(
        from previous: HostwrightManifest, to desired: HostwrightManifest, controlNodeUUID: UUID
    ) throws -> Self? {
        try validate(manifest: previous, nodeUUID: controlNodeUUID, controlNodeUUID: controlNodeUUID)
        let counts = Dictionary(uniqueKeysWithValues: previous.services.map { ($0.name, $0.replicas) })
        let desiredServices = Dictionary(grouping: desired.services, by: \.name)
        guard Set(desiredServices.keys) == Set(counts.keys), desiredServices.values.allSatisfy({ $0.count == 1 }) else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        let desiredCounts = desiredServices.mapValues { $0[0].replicas }
        guard desiredCounts != counts else { return nil }
        guard desiredCounts.allSatisfy({ name, count in (1...counts[name, default: 1]).contains(count) }) else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        var normalized = desired
        for index in normalized.services.indices {
            normalized.services[index].replicas = counts[normalized.services[index].name, default: 0]
        }
        guard try ManifestCanonicalEncoder.encode(normalized) == ManifestCanonicalEncoder.encode(previous) else {
            throw ClusterAssignmentStateError.invalidBinding
        }

        let retained = replicas.filter { $0.replicaIndex < desiredCounts[$0.serviceName, default: 0] }
        let retainedNodes = Set(retained.map(\.nodeUUID))
        let result = Self(projectUUID: projectUUID, replicas: retained,
                          nodeMetadata: nodeMetadata?.filter { retainedNodes.contains($0.nodeUUID) })
        try result.validate(manifest: desired, nodeUUID: controlNodeUUID, controlNodeUUID: controlNodeUUID)
        return result
    }

    private enum CodingKeys: String, CodingKey {
        case projectUUID, replicas, nodeMetadata
    }
}

public struct ClusterRemoteDependencyGate: Equatable, Sendable {
    public let dependent: RuntimeServiceIdentity
    public let requiredReplica: ClusterReplicaPlacement
    public let condition: RuntimeDependencyCondition
}

public struct ClusterPlacementSlice: Equatable, Sendable {
    public let projectUUID: UUID
    public let nodeUUID: UUID
    public let mapping: ManifestRuntimeMappingResult
    public let replicas: [ClusterReplicaPlacement]
    public let remoteDependencies: [ClusterRemoteDependencyGate]
    package let completionServices: Set<String>

    package func ownershipPlacements() throws -> [RuntimeServiceIdentity: ClusterOwnershipPlacement] {
        try Dictionary(uniqueKeysWithValues: replicas.map { replica in
            let identity = RuntimeServiceIdentity(
                projectName: mapping.desiredState.projectName,
                serviceName: replica.serviceName,
                instanceName: replica.replicaIndex == 0 ? nil : "replica-\(replica.replicaIndex)"
            )
            guard let placementID = UUID(uuidString: replica.placementID(projectUUID: projectUUID)) else {
                throw ClusterPlacementError.invalidPlacementID
            }
            return (identity, try ClusterOwnershipPlacement(nodeUUID: nodeUUID, placementID: placementID, epoch: replica.epoch))
        })
    }

    package func projecting(_ desired: DesiredRuntimeState) -> ClusterPlacementSlice {
        let identities = Set(desired.services.map(\.identity))
        let selected = replicas.filter { replica in
            identities.contains(RuntimeServiceIdentity(
                projectName: desired.projectName, serviceName: replica.serviceName,
                instanceName: replica.replicaIndex == 0 ? nil : "replica-\(replica.replicaIndex)"
            ))
        }
        return ClusterPlacementSlice(
            projectUUID: projectUUID, nodeUUID: nodeUUID,
            mapping: ManifestRuntimeMappingResult(
                desiredState: desired, certificates: mapping.certificates, ingress: mapping.ingress,
                tunnelDeclarations: mapping.tunnelDeclarations, issues: mapping.issues
            ), replicas: selected, remoteDependencies: remoteDependencies.filter { identities.contains($0.dependent) },
            completionServices: completionServices
        )
    }
}

public enum ClusterPlacementError: Error, Equatable, Sendable {
    case invalidManifestService(String)
    case unknownService(String)
    case invalidReplicaSet(String)
    case invalidPlacementID
    case invalidPlacementEpoch(serviceName: String, replicaIndex: Int)
    case controlHostRequired(serviceName: String, capabilities: [String])
    case volumeCoLocationRequired(volumes: [String])
}

extension ManifestRuntimeMapper {
    public static func mapClusterSlice(
        _ manifest: HostwrightManifest,
        placements: ClusterPlacementMap,
        nodeUUID: UUID,
        controlNodeUUID: UUID? = nil,
        policy: PlanningPolicy = .default,
        bindMountBaseDirectory: String? = nil,
        unixSocketRootDirectory: String? = nil,
        namedVolumeSources: [String: String] = [:],
        schedulerAdmissionValidated: Bool = false
    ) throws -> ClusterPlacementSlice {
        try placements.validate(manifest: manifest, nodeUUID: nodeUUID, controlNodeUUID: controlNodeUUID)
        let replicasByService = Dictionary(grouping: placements.replicas, by: \.serviceName)
        let localReplicas = placements.replicas.filter { $0.nodeUUID == nodeUUID }
        let mapping = mapProject(
            manifest,
            policy: policy,
            projectResourceUUID: placements.projectUUID.uuidString.lowercased(),
            bindMountBaseDirectory: bindMountBaseDirectory,
            unixSocketRootDirectory: unixSocketRootDirectory,
            namedVolumeSources: namedVolumeSources,
            schedulerAdmissionValidated: schedulerAdmissionValidated,
            selectedReplicas: Dictionary(grouping: localReplicas, by: \.serviceName)
                .mapValues { $0.map(\.replicaIndex) }
        )
        let gates = try mapping.desiredState.services.flatMap { service in
            try service.dependencies.flatMap { dependency -> [ClusterRemoteDependencyGate] in
                guard let placements = replicasByService[dependency.serviceName] else {
                    throw ClusterPlacementError.unknownService(dependency.serviceName)
                }
                return placements.filter { $0.nodeUUID != nodeUUID }.map {
                    ClusterRemoteDependencyGate(
                        dependent: service.identity, requiredReplica: $0, condition: dependency.condition
                    )
                }
            }
        }
        return ClusterPlacementSlice(
            projectUUID: placements.projectUUID,
            nodeUUID: nodeUUID,
            mapping: mapping,
            replicas: localReplicas,
            remoteDependencies: gates,
            completionServices: Set(manifest.services.flatMap { service in
                service.dependsOn.filter { $0.value == .completed }.keys
            })
        )
    }
}
