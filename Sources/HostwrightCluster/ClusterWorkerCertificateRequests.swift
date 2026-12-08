import CryptoKit
import Foundation
import HostwrightControlPlane
import HostwrightState
import X509

public struct ClusterWorkerCertificateRequests: Codable, Equatable, Sendable {
    private static let maximumRequestBytes = 2_048

    public let nodeAgentServerDER: Data
    public let nodeAgentClientDER: Data

    public init(nodeAgentServerDER: Data, nodeAgentClientDER: Data) throws {
        guard (1...Self.maximumRequestBytes).contains(nodeAgentServerDER.count),
              (1...Self.maximumRequestBytes).contains(nodeAgentClientDER.count) else {
            throw ClusterEnrollmentError.invalidCertificateRequest
        }
        self.nodeAgentServerDER = nodeAgentServerDER
        self.nodeAgentClientDER = nodeAgentClientDER
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            nodeAgentServerDER: fields.decode(Data.self, forKey: .nodeAgentServerDER),
            nodeAgentClientDER: fields.decode(Data.self, forKey: .nodeAgentClientDER)
        )
    }

    public func proofContext(
        channelBinding: Data, challenge: Data
    ) throws -> ClusterEnrollmentProofContext {
        try ClusterEnrollmentProofContext(
            channelBinding: channelBinding,
            challenge: challenge,
            keyRequestSHA256: Data(SHA256.hash(data: ControlPlaneCanonicalJSON.encode(self)))
        )
    }

    func validatedPublicKeys(
        for invitation: ClusterEnrollmentInvitation
    ) throws -> (server: Certificate.PublicKey, client: Certificate.PublicKey) {
        try validatedPublicKeys(clusterUUID: invitation.clusterUUID, nodeUUID: invitation.workerNodeUUID)
    }

    func validatedPublicKeys(clusterUUID: UUID, nodeUUID: UUID) throws -> (server: Certificate.PublicKey, client: Certificate.PublicKey) {
        let cluster = ClusterID(uuid: clusterUUID)
        let node = ClusterNodeID(uuid: nodeUUID)
        let server = try Self.validate(nodeAgentServerDER, clusterID: cluster, nodeID: node, role: .nodeAgentServer)
        let client = try Self.validate(nodeAgentClientDER, clusterID: cluster, nodeID: node, role: .nodeAgentClient)
        guard server != client else { throw ClusterEnrollmentError.invalidCertificateRequest }
        return (server, client)
    }

    static func makeRequest(
        privateKey: Certificate.PrivateKey, clusterID: ClusterID, nodeID: ClusterNodeID, role: ClusterCertificateRole
    ) throws -> Data {
        let request = try CertificateSigningRequest(
            version: .v1, subject: subject(clusterID: clusterID, nodeID: nodeID, role: role), privateKey: privateKey,
            attributes: .init(), signatureAlgorithm: .ecdsaWithSHA256
        )
        return try Data(request.serializeAsPEM().derBytes)
    }

    private static func validate(
        _ der: Data, clusterID: ClusterID, nodeID: ClusterNodeID, role: ClusterCertificateRole
    ) throws -> Certificate.PublicKey {
        let request = try decodeRequest(der)
        guard request.version == .v1, request.signatureAlgorithm == .ecdsaWithSHA256,
              request.attributes.isEmpty, request.subject == (try subject(clusterID: clusterID, nodeID: nodeID, role: role)),
              P256.Signing.PublicKey(request.publicKey) != nil,
              request.publicKey.isValidSignature(request.signature, for: request) else {
            throw ClusterEnrollmentError.invalidCertificateRequest
        }
        return request.publicKey
    }

    static func decodeRequest(_ der: Data) throws -> CertificateSigningRequest {
        guard (1...maximumRequestBytes).contains(der.count), let request = try? CertificateSigningRequest(derEncoded: Array(der)) else {
            throw ClusterEnrollmentError.invalidCertificateRequest
        }
        return request
    }

    private static func subject(
        clusterID: ClusterID, nodeID: ClusterNodeID, role: ClusterCertificateRole
    ) throws -> DistinguishedName {
        try DistinguishedName {
            OrganizationName("Hostwright")
            OrganizationalUnitName(clusterID.rawValue)
            CommonName("\(role.rawValue)-\(nodeID.rawValue)")
        }
    }
}
