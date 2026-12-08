import Foundation
import HostwrightControlPlane

public struct ClusterSessionChallenge: Codable, Equatable, Sendable {
    public let apiVersion: Int
    public let protocolLabel: String
    public let challengeID: String
    let operationUUID: UUID?
    public let clusterID: ClusterID
    public let nodeID: ClusterNodeID
    public let membershipEpoch: ClusterMembershipEpoch
    public let subjectID: String
    public let credentialID: String
    public let nonceBase64: String
    public let issuedAtMilliseconds: UInt64
    public let expiresAtMilliseconds: UInt64

    public init(
        challengeID: String,
        clusterID: ClusterID,
        nodeID: ClusterNodeID,
        membershipEpoch: ClusterMembershipEpoch,
        subjectID: String,
        credentialID: String,
        nonceBase64: String,
        issuedAtMilliseconds: UInt64,
        expiresAtMilliseconds: UInt64
    ) throws {
        try self.init(challengeID: challengeID, clusterID: clusterID, nodeID: nodeID, membershipEpoch: membershipEpoch,
            subjectID: subjectID, credentialID: credentialID, nonceBase64: nonceBase64,
            issuedAtMilliseconds: issuedAtMilliseconds, expiresAtMilliseconds: expiresAtMilliseconds, operationUUID: nil)
    }

    init(
        challengeID: String,
        clusterID: ClusterID,
        nodeID: ClusterNodeID,
        membershipEpoch: ClusterMembershipEpoch,
        subjectID: String,
        credentialID: String,
        nonceBase64: String,
        issuedAtMilliseconds: UInt64,
        expiresAtMilliseconds: UInt64,
        operationUUID: UUID?
    ) throws {
        self.apiVersion = ClusterSessionContract.apiVersion
        self.protocolLabel = ClusterSessionContract.protocolLabel
        self.challengeID = challengeID
        self.operationUUID = operationUUID
        self.clusterID = clusterID
        self.nodeID = nodeID
        self.membershipEpoch = membershipEpoch
        self.subjectID = subjectID
        self.credentialID = credentialID
        self.nonceBase64 = nonceBase64
        self.issuedAtMilliseconds = issuedAtMilliseconds
        self.expiresAtMilliseconds = expiresAtMilliseconds
        try validate()
    }

    public func validate() throws {
        guard apiVersion == ClusterSessionContract.apiVersion,
              protocolLabel == ClusterSessionContract.protocolLabel else {
            throw ClusterSessionError.invalidChallenge("protocol")
        }
        try ClusterSessionValidation.uuid(challengeID, field: "challengeID")
        try ClusterSessionValidation.identifier(subjectID, field: "subjectID")
        try ClusterSessionValidation.identifier(credentialID, field: "credentialID")
        guard let nonce = Data(base64Encoded: nonceBase64),
              nonce.count == ClusterSessionContract.nonceByteCount,
              nonce.base64EncodedString() == nonceBase64 else {
            throw ClusterSessionError.invalidChallenge("nonce")
        }
        guard issuedAtMilliseconds < expiresAtMilliseconds else {
            throw ClusterSessionError.invalidChallenge("lifetime")
        }
        guard issuedAtMilliseconds <= UInt64(Int64.max),
              expiresAtMilliseconds <= UInt64(Int64.max) else {
            throw ClusterSessionError.invalidChallenge("timestamp")
        }
    }

    public func canonicalData() throws -> Data {
        try validate()
        return try ControlPlaneCanonicalJSON.encode(self)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let apiVersion = try container.decode(Int.self, forKey: .apiVersion)
        let protocolLabel = try container.decode(String.self, forKey: .protocolLabel)
        guard apiVersion == ClusterSessionContract.apiVersion,
              protocolLabel == ClusterSessionContract.protocolLabel else {
            throw ClusterSessionError.invalidChallenge("protocol")
        }
        try self.init(
            challengeID: container.decode(String.self, forKey: .challengeID),
            clusterID: container.decode(ClusterID.self, forKey: .clusterID),
            nodeID: container.decode(ClusterNodeID.self, forKey: .nodeID),
            membershipEpoch: container.decode(ClusterMembershipEpoch.self, forKey: .membershipEpoch),
            subjectID: container.decode(String.self, forKey: .subjectID),
            credentialID: container.decode(String.self, forKey: .credentialID),
            nonceBase64: container.decode(String.self, forKey: .nonceBase64),
            issuedAtMilliseconds: container.decode(UInt64.self, forKey: .issuedAtMilliseconds),
            expiresAtMilliseconds: container.decode(UInt64.self, forKey: .expiresAtMilliseconds),
            operationUUID: container.decodeIfPresent(UUID.self, forKey: .operationUUID)
        )
    }

    private enum CodingKeys: String, CodingKey {
        case apiVersion
        case protocolLabel
        case challengeID
        case operationUUID
        case clusterID
        case nodeID
        case membershipEpoch
        case subjectID
        case credentialID
        case nonceBase64
        case issuedAtMilliseconds
        case expiresAtMilliseconds
    }
}
