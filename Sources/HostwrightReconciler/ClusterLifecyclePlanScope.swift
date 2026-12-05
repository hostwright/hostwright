import Foundation

public struct ClusterLifecyclePlanScope: Codable, Equatable, Sendable {
    public let nodeUUID: UUID
    public let assignmentGeneration: Int64
    public let placementMapSHA256: String
    public let fencingToken: UUID
    public let operationUUID: UUID
    public let remoteGates: [ClusterLifecycleDependencyGate]

    package init(
        nodeUUID: UUID, assignmentGeneration: Int64, placementMapSHA256: String,
        fencingToken: UUID, operationUUID: UUID, remoteGates: [ClusterLifecycleDependencyGate]
    ) {
        self.nodeUUID = nodeUUID
        self.assignmentGeneration = assignmentGeneration
        self.placementMapSHA256 = placementMapSHA256
        self.fencingToken = fencingToken
        self.operationUUID = operationUUID
        self.remoteGates = remoteGates.sorted { $0.orderingKey.lexicographicallyPrecedes($1.orderingKey) }
    }

    func validate(project: String, nodes: [LifecyclePlanNode]) throws {
        let nodeFence = fencingToken.uuidString.lowercased()
        let projectUUID = UUID(uuidString: project)
        guard assignmentGeneration > 0,
              placementMapSHA256.wholeMatch(of: /[0-9a-f]{64}/) != nil,
              nodes.allSatisfy({ $0.clusterPlacement?.nodeUUID == nodeUUID && $0.fencingToken == nodeFence }),
              remoteGates.count <= ClusterPlanCommitment.maximumDependencyEdges,
              Set(remoteGates).count == remoteGates.count,
              remoteGates == remoteGates.sorted(by: { $0.orderingKey.lexicographicallyPrecedes($1.orderingKey) }),
              remoteGates.allSatisfy({ $0.required.projectUUID == projectUUID && $0.required.nodeUUID != nodeUUID }) else {
            throw LifecyclePlanError.invalidField("Lifecycle plan contains inconsistent cluster assignment scope.")
        }
    }
}
