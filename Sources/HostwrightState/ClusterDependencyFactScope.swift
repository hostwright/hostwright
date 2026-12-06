import Foundation
import HostwrightScheduler

package struct ClusterDependencyFactScope: Sendable {
    let assignment: ClusterAcceptedAssignment
    let targets: Set<ClusterDependencyTarget>

    package init(assignment: ClusterAcceptedAssignment, targets: Set<ClusterDependencyTarget>) throws {
        let binding = assignment.binding
        try assignment.inputs.requireMatching(binding)
        guard targets.count <= SchedulerEngineLimits.absoluteMaxWorkloadCount,
              assignment.nodeUUID != assignment.controlNodeUUID else {
            throw ClusterDependencyFactError.unauthorizedSource
        }
        let targetsByNode = Dictionary(grouping: targets, by: \.nodeUUID)
        guard targetsByNode.values.allSatisfy({ Set($0.map(\.assignmentGeneration)).count == 1 }) else {
            throw ClusterDependencyFactError.unauthorizedSource
        }
        let placements = try JSONDecoder().decode(
            StoredPlacementMap.self, from: Data(assignment.inputs.canonicalPlacementMapJSON.utf8)
        )
        guard placements.projectUUID == binding.projectUUID,
              placements.replicas.contains(where: { $0.nodeUUID == assignment.nodeUUID }) else {
            throw ClusterDependencyFactError.unauthorizedSource
        }
        let remoteCoordinates = Set(placements.replicas.lazy.filter { $0.nodeUUID != assignment.nodeUUID }.map { replica in
            PlacementCoordinate(
                nodeUUID: replica.nodeUUID, epoch: replica.epoch,
                placementID: ClusterOwnershipPlacement.identifier(
                    projectUUID: binding.projectUUID, service: replica.serviceName, replicaIndex: replica.replicaIndex,
                    nodeUUID: replica.nodeUUID, epoch: replica.epoch
                )
            )
        })
        guard targets.allSatisfy({ target in
            target.projectUUID == binding.projectUUID && remoteCoordinates.contains(PlacementCoordinate(
                nodeUUID: target.nodeUUID, epoch: target.placementEpoch, placementID: target.placementID.uuidString.lowercased()
            ))
        }) else { throw ClusterDependencyFactError.unauthorizedSource }
        self.assignment = assignment
        self.targets = targets
    }

}

private struct PlacementCoordinate: Hashable {
    let nodeUUID: UUID
    let epoch: Int64
    let placementID: String
}

struct StoredPlacementMap: Decodable {
    struct Replica: Decodable, Equatable {
        let nodeUUID: UUID
        let epoch: Int64
        let serviceName: String
        let replicaIndex: Int
    }

    let projectUUID: UUID
    let replicas: [Replica]

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        projectUUID = try fields.decode(UUID.self, forKey: .projectUUID)
        var rows = try fields.nestedUnkeyedContainer(forKey: .replicas)
        let limit = SchedulerEngineLimits.absoluteMaxWorkloadCount
        guard (rows.count ?? 0) <= limit else { throw ClusterDependencyFactError.invalidFact }
        var replicas: [Replica] = []
        while !rows.isAtEnd {
            guard replicas.count < limit else { throw ClusterDependencyFactError.invalidFact }
            let replica = try rows.decode(Replica.self)
            guard replica.epoch > 0, replica.replicaIndex >= 0,
                  replica.serviceName.wholeMatch(of: /[a-z0-9][a-z0-9-]{0,62}/) != nil else {
                throw ClusterDependencyFactError.invalidFact
            }
            replicas.append(replica)
        }
        self.replicas = replicas
    }

    private enum CodingKeys: String, CodingKey {
        case projectUUID, replicas
    }
}
