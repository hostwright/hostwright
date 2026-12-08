import CryptoKit
import Foundation

package enum ClusterListenerDecoderHarness {
    package static func evaluateWire(_ bytes: Data) {
        if bytes.count == 1, let marker = bytes.first { _ = ClusterLinkStreamPriority(rawValue: marker) }
        evaluateHandshake(bytes, operation: nil)
        if bytes.count <= ClusterHandshakeFrame.frameLimit(ClusterEnrollmentQUICExchange.Receipt.maximumBytes, traced: true),
           let traced = try? ClusterHandshakeFrame.decodeTraced(bytes) {
            evaluateHandshake(traced.payload, operation: traced.operation)
        }
        _ = try? ClusterEnrolledHeartbeat.decodeCapacity(bytes)
        _ = try? ClusterWorkerRemovalWire.decodeIntent(bytes)
        _ = try? ClusterWorkerRemovalWire.decodeRunProofRequest(bytes)
        _ = try? ClusterWorkerRemovalWire.decodeRunProof(bytes)
        _ = try? ClusterWorkerRemovalWire.decode(ClusterWorkerRemovalWire.Acknowledgement.self, bytes)
        _ = try? ClusterWorkerRotationWire.decode(ClusterWorkerRotationWire.Request.self, bytes)
        _ = try? ClusterWorkerRotationWire.decode(ClusterWorkerRotationWire.Reply.self, bytes)

        _ = try? ClusterWorkerGenerationWire.decodeRequest(bytes)
        _ = try? ClusterWorkerGenerationWire.decodeReply(bytes)
        for selector in ClusterOperationSelector.allCases {
            try? selector.validate(bytes)
        }
        _ = try? ClusterWorkerImagePullWire.decodeRequest(bytes)
        _ = try? ClusterWorkerImagePullWire.decodeReply(bytes)
        _ = try? ClusterWorkerReadinessCollectionWire.decodeRequest(bytes)
        _ = try? ClusterWorkerReadinessCollectionWire.decodeReply(bytes)
        _ = try? ClusterWorkerReadinessWire.decodeRequest(bytes)
        _ = try? ClusterWorkerEventsWire.decodeRequest(bytes)
        _ = try? ClusterWorkerEventsWire.decodeReply(bytes)
        _ = try? ClusterWorkerReplicaObservationWire.decodeRequest(bytes)
        _ = try? ClusterWorkerReplicaObservationWire.decodeReply(bytes)
        _ = try? ClusterWorkerReplicaLogsWire.decodeRequest(bytes)
        _ = try? ClusterWorkerReplicaLogsWire.decodeReply(bytes)
        _ = try? ClusterWorkerReplicaExecWire.decodeRequest(bytes)
        _ = try? ClusterWorkerReplicaExecWire.decodeReply(bytes)
        _ = try? ClusterWorkerPlanSliceWire.decodeRequest(bytes, isOffer: false)
        _ = try? ClusterWorkerPlanSliceWire.decodeRequest(bytes, isOffer: true)
        _ = try? ClusterWorkerPlanSliceWire.decodeReply(bytes)
        _ = try? ClusterWorkerExecuteSliceWire.decodeRequest(bytes)
        _ = try? ClusterWorkerExecuteSliceWire.decodeReply(bytes)
        _ = try? ClusterWorkerRunPreviewWire.decodeRequest(bytes)
        _ = try? ClusterWorkerRunPreviewWire.decodeReply(bytes)
        _ = try? ClusterWorkerRunWire.decodeRequest(bytes)
        _ = try? ClusterWorkerRunWire.decodeReply(bytes)
        _ = try? ClusterWorkerRollingUpdatePlanWire.decodeRequest(bytes)
        _ = try? ClusterWorkerRollingUpdatePlanWire.decodeReply(bytes)
        _ = try? ClusterWorkerRollingUpdatePlanWire.decodePreparation(bytes)
        _ = try? ClusterWorkerRollingUpdateExecuteWire.decodeRequest(bytes)
        _ = try? ClusterWorkerRollingUpdateExecuteWire.decodeReply(bytes)
        _ = try? ClusterGatewayReadinessWire.decodeUpdate(bytes)
        _ = try? ClusterGatewayReadinessWire.decodeReceipt(bytes)
        _ = try? ClusterWorkerServiceStreamWire.decodeRequest(bytes)
        _ = try? ClusterWorkerServiceStreamWire.decodeReply(bytes)
        _ = try? ClusterServiceRelayWire.Request.decode(bytes)
        _ = try? ClusterServiceRelayWire.Reply.decode(bytes)
        _ = try? ClusterWorkerSecretStageWire.decodeRequest(bytes)
        _ = try? ClusterWorkerSecretStageWire.decodeReply(bytes)
        _ = try? ClusterWorkerSecretValueWire.decodeRequest(bytes)
        _ = try? ClusterWorkerSecretValueWire.decodeReceipt(bytes)
        ClusterWorkerSecretValueWire.evaluateValueFrame(bytes)
        _ = try? ClusterRestoreInventoryWire.Request.decode(bytes)
        _ = try? ClusterRestoreInventoryWire.Reply.decode(bytes)
    }

    private static func evaluateHandshake(_ bytes: Data, operation: UUID?) {
        _ = try? ClusterEnrolledLinkHandshake.decodeOpening(bytes) { _ in }
        if (1...ClusterEnrolledLinkHandshake.challengeLimit).contains(bytes.count) {
            _ = try? ClusterSessionWireContract.decodeChallenge(bytes, operation: operation)
        }
        if (1...ClusterLinkWorkerSession.maximumProofBytes).contains(bytes.count) {
            _ = try? ClusterSessionWireContract.decodeProof(bytes)
        }

        _ = try? ClusterEnrollmentQUICExchange.Offer.decode(bytes)
        _ = try? ClusterEnrollmentQUICExchange.Challenge.decode(bytes)
        _ = try? ClusterEnrollmentQUICExchange.Proof.decode(bytes)
        _ = try? ClusterEnrollmentQUICExchange.Receipt.decode(bytes)
    }

    package static func evaluateDER(_ bytes: Data) {
        _ = try? ClusterCertificateValidation.certificate(from: bytes)
        _ = try? ClusterWorkerCertificateRequests.decodeRequest(bytes)
        if (8...72).contains(bytes.count) {
            _ = try? P256.Signing.ECDSASignature(derRepresentation: bytes)
        }
    }
}
