import Crypto
import Foundation
import HostwrightCore
import HostwrightManifest

public struct ClusterAssignmentRecoveryInputs: Codable, Equatable, Sendable {
    public static let maximumManifestBytes = ManifestParser.maximumUTF8Bytes
    public static let maximumPlacementMapBytes = 2_097_152

    public let canonicalManifest: String
    public let canonicalPlacementMapJSON: String
    package var manifestSHA256: String { Self.sha256(canonicalManifest) }
    package var placementMapSHA256: String { Self.sha256(canonicalPlacementMapJSON) }

    public init(canonicalManifest: String, canonicalPlacementMapJSON: String) throws {
        guard (1...Self.maximumManifestBytes).contains(canonicalManifest.utf8.count),
              (1...Self.maximumPlacementMapBytes).contains(canonicalPlacementMapJSON.utf8.count) else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        self.canonicalManifest = canonicalManifest
        self.canonicalPlacementMapJSON = canonicalPlacementMapJSON
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            canonicalManifest: fields.decode(String.self, forKey: .canonicalManifest),
            canonicalPlacementMapJSON: fields.decode(String.self, forKey: .canonicalPlacementMapJSON)
        )
    }

    func requireMatching(_ binding: ClusterAssignmentBinding) throws {
        guard manifestSHA256 == binding.manifestSHA256, placementMapSHA256 == binding.placementMapSHA256 else {
            throw ClusterAssignmentStateError.invalidBinding
        }
    }

    private static func sha256(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

public struct ClusterAcceptedAssignment: Equatable, Sendable {
    public let binding: ClusterAssignmentBinding
    public let inputs: ClusterAssignmentRecoveryInputs
    public let nodeUUID: UUID
    public let controlNodeUUID: UUID
    public let clusterOperationUUID: UUID

    package init(
        binding: ClusterAssignmentBinding, inputs: ClusterAssignmentRecoveryInputs,
        nodeUUID: UUID, controlNodeUUID: UUID, clusterOperationUUID: UUID
    ) {
        self.binding = binding
        self.inputs = inputs
        self.nodeUUID = nodeUUID
        self.controlNodeUUID = controlNodeUUID
        self.clusterOperationUUID = clusterOperationUUID
    }

    func requireCurrent(on connection: SQLiteConnection) throws {
        try requireStored(latest: true, on: connection)
    }

    func requireStored(latest: Bool, on connection: SQLiteConnection) throws {
        let row = try connection.query(
            """
            SELECT 1
            FROM cluster_accepted_assignments AS accepted
            JOIN cluster_assignment_recovery_inputs AS inputs USING (assignment_uuid)
            JOIN cluster_membership AS membership
                ON inputs.cluster_uuid = membership.cluster_uuid AND inputs.node_uuid = membership.node_uuid
                AND inputs.control_node_uuid = membership.control_node_uuid AND inputs.authority_sha256 = membership.ca_certificate_sha256
            WHERE membership.singleton = 1 AND inputs.accepted_release = ?
                AND accepted.cluster_uuid = membership.cluster_uuid
                AND accepted.assignment_uuid = ? AND accepted.project_uuid = ? AND accepted.generation = ?
                AND accepted.fencing_token = ? AND accepted.manifest_sha256 = ?
                AND accepted.placement_map_sha256 = ? AND accepted.node_plan_sha256 = ?
                AND inputs.node_uuid = ? AND inputs.control_node_uuid = ? AND inputs.cluster_operation_uuid = ?
                AND inputs.canonical_manifest = ? AND inputs.placement_map_json = ?
                AND NOT EXISTS (SELECT 1 FROM cluster_worker_reset WHERE completed = 0)
                AND (? = 0 OR NOT EXISTS (
                    SELECT 1 FROM cluster_accepted_assignments AS newer
                    WHERE newer.cluster_uuid = accepted.cluster_uuid AND newer.project_uuid = accepted.project_uuid
                        AND newer.generation > accepted.generation
                ))
            """,
            bindings: [
                .text(HostwrightIdentity.version),
                .text(binding.assignmentUUID.uuidString.lowercased()), .text(binding.projectUUID.uuidString.lowercased()),
                .int64(binding.generation), .text(binding.fencingToken.uuidString.lowercased()),
                .text(binding.manifestSHA256), .text(binding.placementMapSHA256), .text(binding.nodePlanSHA256),
                .text(nodeUUID.uuidString.lowercased()), .text(controlNodeUUID.uuidString.lowercased()),
                .text(clusterOperationUUID.uuidString.lowercased()),
                .text(inputs.canonicalManifest), .text(inputs.canonicalPlacementMapJSON), .int(latest ? 1 : 0)
            ]
        )
        guard row == [["1"]] else { throw ClusterAssignmentStateError.staleAssignment }
    }
}
