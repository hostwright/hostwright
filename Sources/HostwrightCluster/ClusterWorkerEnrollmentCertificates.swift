import Foundation
import HostwrightState
import X509

public struct ClusterWorkerEnrollmentCertificates: Codable, Equatable, Sendable {
    public let authorityDER: Data
    public let nodeAgentServerDER: Data
    public let nodeAgentClientDER: Data

    init(authorityDER: Data, nodeAgentServerDER: Data, nodeAgentClientDER: Data) throws {
        guard [authorityDER, nodeAgentServerDER, nodeAgentClientDER].allSatisfy({
            (1...ClusterCertificateContract.maximumCertificateBytes).contains($0.count)
        }) else { throw ClusterCertificateError.invalidCertificate }
        self.authorityDER = authorityDER
        self.nodeAgentServerDER = nodeAgentServerDER
        self.nodeAgentClientDER = nodeAgentClientDER
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            authorityDER: fields.decode(Data.self, forKey: .authorityDER),
            nodeAgentServerDER: fields.decode(Data.self, forKey: .nodeAgentServerDER),
            nodeAgentClientDER: fields.decode(Data.self, forKey: .nodeAgentClientDER)
        )
    }

    public func verify(
        for token: ClusterEnrollmentToken, matching requests: ClusterWorkerCertificateRequests, now: Date = Date()
    ) throws {
        let invitation = token.invitation
        let keys = try requests.validatedPublicKeys(for: invitation)
        let verifier = try token.pinnedVerifier(authorityDER: authorityDER)
        let nowMilliseconds = UInt64(try ClusterEnrollmentToken.milliseconds(now))

        for (der, key, role) in [(nodeAgentServerDER, keys.server, ClusterCertificateRole.nodeAgentServer),
                                 (nodeAgentClientDER, keys.client, .nodeAgentClient)] {
            let identity = try token.certificateIdentity(node: invitation.workerNodeUUID, role: role)
            _ = try verifier.verify(peerCertificateDER: der, expectedIdentity: identity, nowMilliseconds: nowMilliseconds)
            guard try Certificate(derEncoded: Array(der)).publicKey == key else {
                throw ClusterCertificateError.certificateKeyRejected
            }
        }
    }

    func leafExpiresAtMilliseconds() throws -> Int64 {
        let server = try Certificate(derEncoded: Array(nodeAgentServerDER))
        let client = try Certificate(derEncoded: Array(nodeAgentClientDER))
        return try ClusterEnrollmentToken.milliseconds(min(server.notValidAfter, client.notValidAfter))
    }
}

public struct ClusterWorkerEnrollmentReceipt: Codable, Equatable, Sendable {
    public let certificates: ClusterWorkerEnrollmentCertificates
    public let membershipEpoch: Int64

    init(certificates: ClusterWorkerEnrollmentCertificates, membershipEpoch: Int64) throws {
        guard membershipEpoch > 0 else { throw ClusterEnrollmentError.invalidToken }
        self.certificates = certificates
        self.membershipEpoch = membershipEpoch
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            certificates: fields.decode(ClusterWorkerEnrollmentCertificates.self, forKey: .certificates),
            membershipEpoch: fields.decode(Int64.self, forKey: .membershipEpoch)
        )
    }

}
