import Foundation
import HostwrightCore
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

    func requireCurrent(on connection: SQLiteConnection) throws {
        let binding = assignment.binding
        let row = try connection.query(
            """
            SELECT 1
            FROM cluster_accepted_assignments AS accepted
            JOIN cluster_assignment_recovery_inputs AS inputs USING (assignment_uuid)
            JOIN cluster_membership AS membership
                ON inputs.cluster_uuid = membership.cluster_uuid AND inputs.node_uuid = membership.node_uuid
                AND inputs.control_node_uuid = membership.control_node_uuid AND inputs.authority_sha256 = membership.ca_certificate_sha256
            WHERE membership.singleton = 1 AND inputs.accepted_release = ?
                AND accepted.assignment_uuid = ? AND accepted.project_uuid = ? AND accepted.generation = ?
                AND accepted.fencing_token = ? AND accepted.manifest_sha256 = ?
                AND accepted.placement_map_sha256 = ? AND accepted.node_plan_sha256 = ?
                AND inputs.node_uuid = ? AND inputs.control_node_uuid = ? AND inputs.cluster_operation_uuid = ?
                AND inputs.canonical_manifest = ? AND inputs.placement_map_json = ?
                AND NOT EXISTS (SELECT 1 FROM cluster_worker_reset WHERE completed = 0)
                AND NOT EXISTS (
                    SELECT 1 FROM cluster_accepted_assignments AS newer
                    LEFT JOIN cluster_assignment_recovery_inputs AS newer_inputs USING (assignment_uuid)
                    WHERE newer.project_uuid = accepted.project_uuid AND newer.generation > accepted.generation
                        AND (newer_inputs.cluster_uuid IS NULL OR newer_inputs.cluster_uuid = membership.cluster_uuid)
                )
            """,
            bindings: [
                .text(HostwrightIdentity.version),
                .text(binding.assignmentUUID.uuidString.lowercased()), .text(binding.projectUUID.uuidString.lowercased()),
                .int64(binding.generation), .text(binding.fencingToken.uuidString.lowercased()),
                .text(binding.manifestSHA256), .text(binding.placementMapSHA256), .text(binding.nodePlanSHA256),
                .text(assignment.nodeUUID.uuidString.lowercased()), .text(assignment.controlNodeUUID.uuidString.lowercased()),
                .text(assignment.clusterOperationUUID.uuidString.lowercased()),
                .text(assignment.inputs.canonicalManifest), .text(assignment.inputs.canonicalPlacementMapJSON)
            ]
        )
        guard row == [["1"]] else { throw ClusterAssignmentStateError.staleAssignment }
    }
}

private struct PlacementCoordinate: Hashable {
    let nodeUUID: UUID
    let epoch: Int64
    let placementID: String
}

private struct StoredPlacementMap: Decodable {
    struct Replica: Decodable {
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
