import Crypto
import Foundation
import HostwrightManifest

public struct ClusterAssignmentRecoveryInputs: Equatable, Sendable {
    public static let maximumManifestBytes = ManifestParser.maximumUTF8Bytes
    public static let maximumPlacementMapBytes = 2_097_152

    public let canonicalManifest: String
    public let canonicalPlacementMapJSON: String
    var manifestSHA256: String { Self.sha256(canonicalManifest) }
    var placementMapSHA256: String { Self.sha256(canonicalPlacementMapJSON) }

    public init(canonicalManifest: String, canonicalPlacementMapJSON: String) throws {
        guard (1...Self.maximumManifestBytes).contains(canonicalManifest.utf8.count),
              (1...Self.maximumPlacementMapBytes).contains(canonicalPlacementMapJSON.utf8.count) else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        self.canonicalManifest = canonicalManifest
        self.canonicalPlacementMapJSON = canonicalPlacementMapJSON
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
}
