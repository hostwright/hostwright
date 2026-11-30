import CryptoKit
import Foundation
import HostwrightControlPlane
import HostwrightState
import X509

struct ClusterEnrollmentRecoveryProof: Codable, Equatable, Sendable {
    let serverSignature: Data
    let clientSignature: Data

    init(serverSignature: Data, clientSignature: Data) throws {
        guard [serverSignature, clientSignature].allSatisfy({ (8...72).contains($0.count) }) else {
            throw ClusterEnrollmentError.invalidProof
        }
        self.serverSignature = serverSignature
        self.clientSignature = clientSignature
    }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            serverSignature: fields.decode(Data.self, forKey: .serverSignature),
            clientSignature: fields.decode(Data.self, forKey: .clientSignature)
        )
    }

    func verify(
        for invitation: ClusterEnrollmentInvitation, requests: ClusterWorkerCertificateRequests,
        certificates: ClusterWorkerEnrollmentCertificates, context: ClusterEnrollmentProofContext
    ) throws {
        let keys = try requests.validatedPublicKeys(for: invitation)
        let message = try Self.input(invitation: invitation, context: context)
        for (expected, data, signature) in [(keys.server, certificates.nodeAgentServerDER, serverSignature),
                                             (keys.client, certificates.nodeAgentClientDER, clientSignature)] {
            let enrolled = try Certificate(derEncoded: Array(data)).publicKey
            guard enrolled == expected, let key = P256.Signing.PublicKey(enrolled),
                  let signature = try? P256.Signing.ECDSASignature(derRepresentation: signature),
                  key.isValidSignature(signature, for: message) else { throw ClusterEnrollmentError.invalidProof }
        }
    }

    static func input(invitation: ClusterEnrollmentInvitation, context: ClusterEnrollmentProofContext) throws -> Data {
        try ControlPlaneCanonicalJSON.encode(RecoveryInput(invitation: invitation, context: context))
    }

    private struct RecoveryInput: Encodable {
        let purpose: String
        let invitation: ClusterEnrollmentInvitation
        let context: ClusterEnrollmentProofContext

        init(invitation: ClusterEnrollmentInvitation, context: ClusterEnrollmentProofContext) {
            purpose = "hostwright.cluster.enrollment-receipt-recovery.v1"
            self.invitation = invitation
            self.context = context
        }
    }
}
