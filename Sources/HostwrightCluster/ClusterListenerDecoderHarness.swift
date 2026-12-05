import CryptoKit
import Foundation

package enum ClusterListenerDecoderHarness {
    package static func evaluateWire(_ bytes: Data) {
        if bytes.count == 1, let marker = bytes.first { _ = ClusterLinkStreamPriority(rawValue: marker) }
        _ = try? ClusterEnrolledLinkHandshake.decodeOpening(bytes) { _ in }
        if (1...ClusterEnrolledLinkHandshake.challengeLimit).contains(bytes.count) {
            _ = try? ClusterSessionWireContract.decodeChallenge(bytes)
        }
        if (1...ClusterLinkWorkerSession.maximumProofBytes).contains(bytes.count) {
            _ = try? ClusterSessionWireContract.decodeProof(bytes)
        }

        _ = try? ClusterEnrollmentQUICExchange.Offer.decode(bytes)
        _ = try? ClusterEnrollmentQUICExchange.Challenge.decode(bytes)
        _ = try? ClusterEnrollmentQUICExchange.Proof.decode(bytes)
        _ = try? ClusterEnrollmentQUICExchange.Receipt.decode(bytes)
        _ = try? ClusterEnrolledHeartbeat.decodeCapacity(bytes)
        _ = try? ClusterWorkerRemovalWire.decodeIntent(bytes)
        _ = try? ClusterWorkerRemovalWire.decode(ClusterWorkerRemovalWire.Acknowledgement.self, bytes)
        _ = try? ClusterWorkerRotationWire.decode(ClusterWorkerRotationWire.Request.self, bytes)
        _ = try? ClusterWorkerRotationWire.decode(ClusterWorkerRotationWire.Reply.self, bytes)
    }

    package static func evaluateDER(_ bytes: Data) {
        _ = try? ClusterCertificateValidation.certificate(from: bytes)
        _ = try? ClusterWorkerCertificateRequests.decodeRequest(bytes)
        if (8...72).contains(bytes.count) {
            _ = try? P256.Signing.ECDSASignature(derRepresentation: bytes)
        }
    }
}
