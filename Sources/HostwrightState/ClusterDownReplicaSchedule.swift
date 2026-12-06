import Crypto
import Foundation
import HostwrightControlPlane
import HostwrightScheduler

package struct ClusterDownReplicaSchedule: Codable, Equatable, Sendable {
    package let projectUUID: UUID
    package let waves: [[ClusterOwnershipPlacement]]

    package init(projectUUID: UUID, waves: [[ClusterOwnershipPlacement]]) throws {
        let limit = SchedulerEngineLimits.absoluteMaxWorkloadCount
        guard !waves.isEmpty, waves.count <= limit else { throw ClusterAssignmentStateError.invalidBinding }
        var identifiers = Set<UUID>()
        for wave in waves {
            guard !wave.isEmpty, wave.count <= limit - identifiers.count else { throw ClusterAssignmentStateError.invalidBinding }
            for replica in wave {
                guard identifiers.insert(replica.placementID).inserted else { throw ClusterAssignmentStateError.invalidBinding }
            }
        }
        self.projectUUID = projectUUID
        self.waves = waves.map { $0.sorted { $0.placementID.uuidString < $1.placementID.uuidString } }
    }

    package init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let waves = try fields.decode([[ClusterOwnershipPlacement]].self, forKey: .waves)
        try self.init(projectUUID: fields.decode(UUID.self, forKey: .projectUUID), waves: waves)
        guard waves == self.waves else { throw ClusterAssignmentStateError.invalidBinding }
    }

    package func sha256() throws -> String {
        let input = Data("hostwright.cluster.down-replica-schedule.v1\n".utf8) + (try ControlPlaneCanonicalJSON.encode(self))
        return SHA256.hash(data: input).map { String(format: "%02x", $0) }.joined()
    }

    package func requireMatchingPlacements(in inputs: ClusterAssignmentRecoveryInputs, project: UUID, nodes: Set<UUID>) throws {
        let map = try JSONDecoder().decode(StoredPlacementMap.self, from: Data(inputs.canonicalPlacementMapJSON.utf8))
        let scheduled = Dictionary(uniqueKeysWithValues: waves.joined().map { ($0.placementID.uuidString.lowercased(), $0) })
        guard projectUUID == project, map.projectUUID == project, map.replicas.count == scheduled.count,
              Set(map.replicas.map(\.nodeUUID)) == nodes else { throw ClusterAssignmentStateError.invalidBinding }
        var remaining = scheduled
        for replica in map.replicas {
            let id = ClusterOwnershipPlacement.identifier(projectUUID: project, service: replica.serviceName,
                replicaIndex: replica.replicaIndex, nodeUUID: replica.nodeUUID, epoch: replica.epoch)
            guard let match = remaining.removeValue(forKey: id), match.nodeUUID == replica.nodeUUID, match.epoch == replica.epoch
            else { throw ClusterAssignmentStateError.invalidBinding }
        }
        guard remaining.isEmpty else { throw ClusterAssignmentStateError.invalidBinding }
    }
}
