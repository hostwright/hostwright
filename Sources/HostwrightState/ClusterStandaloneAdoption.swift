import Foundation
import HostwrightRuntime

enum ClusterStandaloneAdoption {
    static func adopt(nodeUUID: UUID, on connection: SQLiteConnection) throws {
        let nodeID = nodeUUID.uuidString.lowercased()
        let rows = try connection.query("""
            SELECT id, name, resource_uuid FROM projects
            WHERE id = 'project-' || name AND resource_uuid IS NOT NULL ORDER BY id
            """)
        var projects: [String: (name: String, uuid: UUID)] = [:]
        for row in rows {
            guard let id = row[0], let name = row[1], let project = row[2].flatMap(UUID.init(uuidString:)) else {
                throw StateStoreError.invalidRecord("A standalone project has an invalid identity.")
            }
            try connection.run("""
                INSERT INTO cluster_adopted_projects (project_uuid, project_id, project_name, control_node_uuid)
                VALUES (?, ?, ?, ?)
                """, bindings: [.text(project.uuidString.lowercased()), .text(id), .text(name), .text(nodeID)])
            projects[id] = (name, project)
        }

        var adoptedPlacements: Set<UUID> = []
        for ownership in try OwnershipRepository.clusterAdoptableContainers(on: connection) {
            guard let id = ownership.projectID, let project = projects[id], let service = ownership.serviceName,
                  ownership.projectResourceUUID == project.uuid.uuidString.lowercased(),
                  RuntimeProviderBinding.stableID(for: ownership.runtimeAdapter) != nil,
                  let identity = OwnershipRepository.runtimeHintIdentity(for: ownership, projectName: project.name, serviceName: service),
                  let index = replicaIndex(identity.instanceName), try isActive(ownership) else { continue }
            let placement = ClusterOwnershipPlacement.identifier(
                projectUUID: project.uuid, service: service, replicaIndex: index, nodeUUID: nodeUUID, epoch: 1
            )
            guard let placementID = UUID(uuidString: placement) else {
                throw StateStoreError.invalidRecord("A standalone replica has an invalid placement identity.")
            }
            guard adoptedPlacements.insert(placementID).inserted else {
                throw ClusterIdentityBootstrapError.conflictingStandaloneReplica(project: project.name, service: service, index: index)
            }
            try ClusterOwnershipPlacement(nodeUUID: nodeUUID, placementID: placementID, epoch: 1).bind(to: ownership, on: connection)
            try connection.run("""
                INSERT INTO cluster_adopted_replicas (project_uuid, service_name, replica_index, placement_id)
                VALUES (?, ?, ?, ?)
                """, bindings: [.text(project.uuid.uuidString.lowercased()), .text(service), .int(index), .text(placement)])
        }
    }

    private static func replicaIndex(_ instanceName: String?) -> Int? {
        guard let instanceName else { return 0 }
        guard instanceName.hasPrefix("replica-"), let index = Int(instanceName.dropFirst(8)), index > 0,
              "replica-\(index)" == instanceName else { return nil }
        return index
    }

    private static func isActive(_ record: OwnershipRecord) throws -> Bool {
        guard let authority = try OwnershipAuthorityMetadata.decode(from: record.metadataJSONRedacted) else { return true }
        try authority.validate(for: record)
        return authority.deletionTimestamp == nil && authority.finalizers.allSatisfy { $0.state == .active }
    }
}
