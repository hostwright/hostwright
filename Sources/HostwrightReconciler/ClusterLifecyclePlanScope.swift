import Foundation

public struct ClusterLifecyclePlanScope: Codable, Equatable, Sendable {
    public let nodeUUID: UUID
    public let assignmentGeneration: Int64
    public let placementMapSHA256: String
    public let fencingToken: UUID
    public let operationUUID: UUID
    public let remoteGates: [ClusterLifecycleDependencyGate]
    package let down: Down?
    package let imageTrustPolicySHA256: String?
    package let supersededStop: SupersededStop?

    package struct SupersededStop: Codable, Equatable, Sendable {
        package let assignmentUUID: UUID
        package let predecessor: UUID
        package let predecessorOperation: UUID
        package let predecessorFence: UUID
        package let retainedOwnershipFence: UUID?
        package let retainsLocalPlacements: Bool?

        package init(assignmentUUID: UUID, predecessor: UUID, predecessorOperation: UUID, predecessorFence: UUID,
                     retainedOwnershipFence: UUID? = nil, retainsLocalPlacements: Bool = false) {
            self.assignmentUUID = assignmentUUID
            self.predecessor = predecessor
            self.predecessorOperation = predecessorOperation
            self.predecessorFence = predecessorFence
            self.retainedOwnershipFence = retainedOwnershipFence
            self.retainsLocalPlacements = retainsLocalPlacements ? true : nil
        }
    }

    package struct Down: Codable, Equatable, Sendable {
        package let assignmentUUID: UUID
        package let previousAssignmentUUID: UUID
        package let previousOperationUUID: UUID
        package let scheduleSHA256: String

        package init(assignmentUUID: UUID, previousAssignmentUUID: UUID, previousOperationUUID: UUID, scheduleSHA256: String) {
            self.assignmentUUID = assignmentUUID
            self.previousAssignmentUUID = previousAssignmentUUID
            self.previousOperationUUID = previousOperationUUID
            self.scheduleSHA256 = scheduleSHA256
        }
    }

    package init(
        nodeUUID: UUID, assignmentGeneration: Int64, placementMapSHA256: String,
        fencingToken: UUID, operationUUID: UUID, remoteGates: [ClusterLifecycleDependencyGate], down: Down? = nil,
        imageTrustPolicySHA256: String? = nil,
        supersededStop: SupersededStop? = nil
    ) {
        self.nodeUUID = nodeUUID
        self.assignmentGeneration = assignmentGeneration
        self.placementMapSHA256 = placementMapSHA256
        self.fencingToken = fencingToken
        self.operationUUID = operationUUID
        self.remoteGates = remoteGates.sorted { $0.orderingKey.lexicographicallyPrecedes($1.orderingKey) }
        self.down = down
        self.imageTrustPolicySHA256 = imageTrustPolicySHA256
        self.supersededStop = supersededStop
    }

    func validate(command: LifecycleCommand, project: String, nodes: [LifecyclePlanNode]) throws {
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
        if let imageTrustPolicySHA256 {
            guard command == .up, imageTrustPolicySHA256.wholeMatch(of: /[0-9a-f]{64}/) != nil else {
                throw LifecyclePlanError.invalidField("Lifecycle plan contains inconsistent delegated image trust scope.")
            }
        }
        if let stop = supersededStop {
            let ownershipFence = stop.retainedOwnershipFence ?? stop.predecessorFence
            let expectedAction: LifecyclePlanAction = stop.retainsLocalPlacements == true ? .verify : .stop
            guard command == .stop, assignmentGeneration > 1, down == nil, remoteGates.isEmpty, !nodes.isEmpty,
                  stop.retainsLocalPlacements != false,
                  stop.predecessor != stop.assignmentUUID, stop.predecessorOperation != operationUUID,
                  stop.predecessorFence != fencingToken, ownershipFence != fencingToken,
                  try nodes.allSatisfy({ node in
                      try node.action == expectedAction && node.supersededStopWitness().sourceFencingToken == ownershipFence.uuidString.lowercased()
                  })
            else { throw LifecyclePlanError.invalidField("Lifecycle plan contains inconsistent superseded stop scope.") }
        }
        if let down {
            guard command == .down, assignmentGeneration > 1, down.previousOperationUUID != operationUUID,
                  down.assignmentUUID != down.previousAssignmentUUID,
                  down.scheduleSHA256.wholeMatch(of: /[0-9a-f]{64}/) != nil else {
                throw LifecyclePlanError.invalidField("Lifecycle plan contains inconsistent cluster teardown scope.")
            }
        }
    }
}
