import Foundation
import HostwrightRuntime

public struct ClusterNodePlanReference: Codable, Equatable, Sendable {
    public let nodeUUID: UUID
    public let assignmentGeneration: Int64
    public let nodePlanSHA256: String

    public init(nodeUUID: UUID, assignmentGeneration: Int64, nodePlanSHA256: String) throws {
        guard assignmentGeneration > 0, nodePlanSHA256.wholeMatch(of: /[0-9a-f]{64}/) != nil else {
            throw ClusterPlanCommitmentError.invalidNodePlan(nodeUUID)
        }
        self.nodeUUID = nodeUUID
        self.assignmentGeneration = assignmentGeneration
        self.nodePlanSHA256 = nodePlanSHA256
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            nodeUUID: fields.decode(UUID.self, forKey: .nodeUUID),
            assignmentGeneration: fields.decode(Int64.self, forKey: .assignmentGeneration),
            nodePlanSHA256: fields.decode(String.self, forKey: .nodePlanSHA256)
        )
    }

    public func requireMatchingPlan(nodeUUID: UUID, generation: Int64, recomputedPlan: LifecyclePlan) throws {
        guard self.nodeUUID == nodeUUID, assignmentGeneration == generation,
              nodePlanSHA256 == recomputedPlan.planSHA256 else { throw ClusterPlanCommitmentError.confirmationMismatch }
    }
}

public struct ClusterPlanDependencyEdge: Codable, Equatable, Hashable, Sendable {
    public let dependent: ClusterReplicaPlacement
    public let prerequisite: ClusterReplicaPlacement
    public let condition: RuntimeDependencyCondition

    public init(dependent: ClusterReplicaPlacement, prerequisite: ClusterReplicaPlacement, condition: RuntimeDependencyCondition) {
        self.dependent = dependent
        self.prerequisite = prerequisite
        self.condition = condition
    }

    fileprivate var orderingKey: [String] {
        Self.key(dependent) + Self.key(prerequisite) + [condition.rawValue]
    }

    private static func key(_ placement: ClusterReplicaPlacement) -> [String] {
        [placement.nodeUUID.uuidString.lowercased(), placement.serviceName, String(placement.replicaIndex), String(placement.epoch)]
    }
}

public struct ClusterPlanCommitment: Codable, Equatable, Sendable {
    package static let maximumNodes = 512
    package static let maximumDependencyEdges = 65_536

    public let nodePlans: [ClusterNodePlanReference]
    public let crossNodeDependencyEdges: [ClusterPlanDependencyEdge]
    public let clusterPlanSHA256: String

    public init(nodePlans: [ClusterNodePlanReference], slices: [ClusterPlacementSlice]) throws {
        let suppliedNodes = Set(slices.map(\.nodeUUID))
        guard suppliedNodes == Set(nodePlans.map(\.nodeUUID)), suppliedNodes.count == slices.count,
              Set(slices.map(\.projectUUID)).count == 1 else { throw ClusterPlanCommitmentError.invalidNodeSet }
        let edges = try slices.flatMap { slice in
            try slice.remoteDependencies.map { gate in
                guard let dependent = slice.replicas.first(where: { replica in
                    replica.serviceName == gate.dependent.serviceName
                        && gate.dependent.instanceName == (replica.replicaIndex == 0 ? nil : "replica-\(replica.replicaIndex)")
                }) else { throw ClusterPlanCommitmentError.invalidDependencies }
                return ClusterPlanDependencyEdge(dependent: dependent, prerequisite: gate.requiredReplica, condition: gate.condition)
            }
        }
        try self.init(nodePlans: nodePlans, crossNodeDependencyEdges: edges)
    }

    public init(nodePlans: [ClusterNodePlanReference], crossNodeDependencyEdges: [ClusterPlanDependencyEdge] = []) throws {
        guard (1...Self.maximumNodes).contains(nodePlans.count) else { throw ClusterPlanCommitmentError.invalidNodeSet }
        let nodes = Set(nodePlans.map(\.nodeUUID))
        guard nodes.count == nodePlans.count else { throw ClusterPlanCommitmentError.invalidNodeSet }
        guard crossNodeDependencyEdges.count <= Self.maximumDependencyEdges,
              Set(crossNodeDependencyEdges).count == crossNodeDependencyEdges.count,
              crossNodeDependencyEdges.allSatisfy({ edge in
                  edge.dependent.nodeUUID != edge.prerequisite.nodeUUID
                      && [edge.dependent, edge.prerequisite].allSatisfy { replica in
                          nodes.contains(replica.nodeUUID) && replica.replicaIndex >= 0 && replica.epoch > 0
                              && replica.serviceName.wholeMatch(of: /[a-z0-9][a-z0-9-]{0,62}/) != nil
                      }
              }) else { throw ClusterPlanCommitmentError.invalidDependencies }

        let plans = nodePlans.sorted { $0.nodeUUID.uuidString < $1.nodeUUID.uuidString }
        let edges = crossNodeDependencyEdges.sorted { $0.orderingKey.lexicographicallyPrecedes($1.orderingKey) }
        self.nodePlans = plans
        self.crossNodeDependencyEdges = edges
        clusterPlanSHA256 = try LifecycleCanonicalJSON.sha256(LifecycleCanonicalJSON.encode(
            ConfirmationInput(nodePlans: plans, crossNodeDependencyEdges: edges)
        ))
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            nodePlans: fields.decode([ClusterNodePlanReference].self, forKey: .nodePlans),
            crossNodeDependencyEdges: fields.decode([ClusterPlanDependencyEdge].self, forKey: .crossNodeDependencyEdges)
        )
        try requireConfirmation(fields.decode(String.self, forKey: .clusterPlanSHA256))
    }

    public func requireConfirmation(_ confirmedSHA256: String) throws {
        guard confirmedSHA256 == clusterPlanSHA256 else { throw ClusterPlanCommitmentError.confirmationMismatch }
    }

    public func requireCoLocatedDependencies() throws {
        if let edge = crossNodeDependencyEdges.first {
            throw ClusterPlanCommitmentError.crossNodeDependency(
                dependent: edge.dependent.serviceName, prerequisite: edge.prerequisite.serviceName
            )
        }
    }

    private struct ConfirmationInput: Encodable {
        let nodePlans: [ClusterNodePlanReference]
        let crossNodeDependencyEdges: [ClusterPlanDependencyEdge]
    }
}

public enum ClusterPlanCommitmentError: Error, Equatable, Sendable {
    case invalidNodeSet, invalidDependencies, invalidNodePlan(UUID), confirmationMismatch
    case crossNodeDependency(dependent: String, prerequisite: String)
}
