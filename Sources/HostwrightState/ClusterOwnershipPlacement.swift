import Foundation
import HostwrightCore

public struct ClusterOwnershipPlacement: Codable, Equatable, Sendable {
    public let nodeUUID: UUID
    public let placementID: UUID
    public let epoch: Int64

    public init(nodeUUID: UUID, placementID: UUID, epoch: Int64) throws {
        guard epoch > 0 else {
            throw StateStoreError.invalidRecord("A cluster placement epoch must be positive.")
        }
        self.nodeUUID = nodeUUID
        self.placementID = placementID
        self.epoch = epoch
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            nodeUUID: fields.decode(UUID.self, forKey: .nodeUUID), placementID: fields.decode(UUID.self, forKey: .placementID),
            epoch: fields.decode(Int64.self, forKey: .epoch)
        )
    }

    static var schemaAvailable: Bool { MigrationRunner.latestSchemaVersion >= ClusterStateSchema.version }

    public static func identifier(projectUUID: UUID, service: String, replicaIndex: Int, nodeUUID: UUID, epoch: Int64) -> String {
        HostwrightResourceUUID.legacy(
            kind: "cluster-placement",
            identifier: [
                projectUUID.uuidString.lowercased(), service, String(replicaIndex), nodeUUID.uuidString.lowercased(), String(epoch)
            ].joined(separator: ":")
        )
    }

    static func decode(_ columns: ArraySlice<String?>) throws -> Self? {
        guard !columns.isEmpty, columns.contains(where: { $0 != nil }) else { return nil }
        let values = Array(columns)
        guard values.count == 3,
              let node = values[0], let nodeUUID = UUID(uuidString: node),
              let placement = values[1], let placementID = UUID(uuidString: placement),
              let rawEpoch = values[2], let epoch = Int64(rawEpoch) else {
            throw StateStoreError.invalidRecord("Could not decode cluster ownership placement.")
        }
        return try Self(nodeUUID: nodeUUID, placementID: placementID, epoch: epoch)
    }

    static func containers(projectUUID: UUID, nodeUUID: UUID, on connection: SQLiteConnection) throws -> [OwnershipRecord] {
        try connection.query(
            """
            SELECT \(ownershipRecordColumns) FROM ownership_records
            WHERE resource_type = 'container' AND project_resource_uuid = ? AND node_uuid = ?
            ORDER BY resource_identifier, runtime_adapter
            """,
            bindings: [.text(projectUUID.uuidString.lowercased()), .text(nodeUUID.uuidString.lowercased())]
        ).map(ownershipRecord(from:))
    }

    func bind(to ownership: OwnershipRecord, on connection: SQLiteConnection) throws {
        guard Self.schemaAvailable, ownership.resourceType == "container",
              let project = ownership.projectResourceUUID, let service = ownership.serviceName else {
            throw StateStoreError.invalidRecord("Cluster ownership placement requires schema v25 and a service container.")
        }
        try connection.run(
            """
            UPDATE ownership_records
            SET node_uuid = ?, placement_id = ?, placement_epoch = ?
            WHERE id = ? AND resource_identifier = ? AND runtime_adapter = ?
              AND resource_type = 'container' AND project_resource_uuid = ? AND service_name = ?
              AND resource_uuid = ? AND fencing_token = ? AND placement_id IS NULL
            """,
            bindings: [
                .text(nodeUUID.uuidString.lowercased()),
                .text(placementID.uuidString.lowercased()),
                .int64(epoch),
                .text(ownership.id),
                .text(ownership.resourceIdentifier),
                .text(ownership.runtimeAdapter),
                .text(project),
                .text(service),
                .text(ownership.resourceUUID),
                .text(ownership.fencingToken)
            ]
        )
        guard try connection.query("SELECT changes()").first?.first == "1" else {
            throw StateStoreError.invalidRecord("The exact unbound ownership record changed before placement could be bound.")
        }
    }
}

extension OwnershipRepository {
    static func clusterAdoptableContainers(on connection: SQLiteConnection) throws -> [OwnershipRecord] {
        try connection.query(
            """
            SELECT \(ownershipRecordColumns) FROM ownership_records
            WHERE resource_type = 'container' AND placement_id IS NULL
            ORDER BY project_id, service_name, resource_uuid
            """
        ).map(ownershipRecord(from:))
    }
}
