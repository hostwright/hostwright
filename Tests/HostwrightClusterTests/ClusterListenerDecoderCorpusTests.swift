import CryptoKit
import Foundation
import HostwrightCore
import HostwrightState
import XCTest

@testable import HostwrightCluster

final class ClusterListenerDecoderCorpusTests: XCTestCase {
    private var corpus: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("HostwrightCriticalFuzzer/Corpus")
    }

    func testFramedCorpusReachesEveryDecoder() throws {
        let root = corpus.appendingPathComponent("cluster-link-frame-v1")
        func payload(_ name: String) throws -> Data {
            try ClusterLinkFrame.decodeSingleFrame(Data(contentsOf: root.appendingPathComponent(name + ".bin")))
        }

        _ = try ClusterSessionWireContract.decodeChallenge(payload("session-challenge"))
        _ = try ClusterSessionWireContract.decodeProof(payload("session-proof"))
        _ = try ClusterSessionWireContract.decodeSession(payload("session"))
        _ = try ClusterSessionWireContract.decodeHandoff(payload("handoff"))
        _ = try ClusterRemoteOperationIntentWireContract.decode(payload("operation-intent"))
    }

    func testWireCorpusReachesEveryDecoder() throws {
        let root = corpus.appendingPathComponent("cluster-listener-wire-v1")
        func seed(_ name: String) throws -> Data { try Data(contentsOf: root.appendingPathComponent(name)) }

        for marker in ["priority-1.bin", "priority-2.bin"] {
            let value = try XCTUnwrap(seed(marker).first)
            XCTAssertNotNil(ClusterLinkStreamPriority(rawValue: value))
        }
        for purpose in ["session-opening-2.bin", "session-opening-3.bin", "session-opening-4.bin"] {
            let (epoch, _) = try ClusterEnrolledLinkHandshake.decodeOpening(seed(purpose)) { _ in }
            XCTAssertEqual(epoch.value, 2)
        }

        _ = try ClusterSessionWireContract.decodeChallenge(seed("session-challenge.json"))
        _ = try ClusterSessionWireContract.decodeProof(seed("session-proof.json"))
        _ = try ClusterEnrollmentQUICExchange.Offer.decode(seed("enrollment-offer.json"))
        _ = try ClusterEnrollmentQUICExchange.Challenge.decode(seed("enrollment-challenge.json"))
        _ = try ClusterEnrollmentQUICExchange.Proof.decode(seed("enrollment-worker-proof.json"))
        _ = try ClusterEnrollmentQUICExchange.Receipt.decode(seed("enrollment-receipt.json"))
        _ = try ClusterEnrolledHeartbeat.decodeCapacity(seed("capacity-report.json"))
        _ = try ClusterWorkerRemovalWire.decodeIntent(seed("removal-intent.json"))
        _ = try ClusterWorkerRemovalWire.decode(
            ClusterWorkerRemovalWire.Acknowledgement.self, seed("removal-acknowledgement.json")
        )
        _ = try ClusterWorkerRotationWire.decode(ClusterWorkerRotationWire.Request.self, seed("rotation-stage.json"))
        _ = try ClusterWorkerRotationWire.decode(ClusterWorkerRotationWire.Reply.self, seed("rotation-confirmed.json"))
        _ = try ClusterGatewayReadinessWire.decodeReceipt(seed("gateway-readiness-receipt.json"))
        _ = try ClusterWorkerReplicaObservationWire.decodeReply(seed("replica-observation-reply.json"))
        _ = try ClusterWorkerReplicaLogsWire.decodeReply(seed("replica-logs-reply.json"))
        let execBytes = try seed("replica-exec-request.json")
        let exec = try JSONDecoder().decode(ClusterWorkerReplicaExecQuery.self, from: execBytes)
        if exec.target.controlRelease == HostwrightIdentity.version {
            _ = try ClusterWorkerReplicaExecWire.decodeRequest(execBytes)
        } else {
            XCTAssertThrowsError(try ClusterWorkerReplicaExecWire.decodeRequest(execBytes)) {
                XCTAssertEqual($0 as? ClusterNodeSessionError, .versionSkew)
            }
        }
        let execReply = try ClusterWorkerReplicaExecWire.decodeReply(seed("replica-exec-reply.json"))
        try execReply.validate(for: exec)
        let relayBytes = try seed("service-relay-request.json")
        let relay = try ClusterServiceRelayWire.Request.decode(relayBytes)
        let receipt = try ClusterServiceRelayWire.Reply.decode(seed("service-relay-reply.json"))
        XCTAssertEqual(receipt.requestUUID, relay.requestUUID)
        XCTAssertEqual(receipt.requestDigest, Data(SHA256.hash(data: relayBytes)))
    }

    func testTracedHandshakeCorpusBindsTheOpeningAndSignedChallenge() throws {
        let root = corpus.appendingPathComponent("cluster-listener-wire-v1")
        let opening = try ClusterHandshakeFrame.decodeTraced(Data(contentsOf: root.appendingPathComponent("traced-session-opening.bin")))
        let challenge = try ClusterHandshakeFrame.decodeTraced(Data(contentsOf: root.appendingPathComponent("traced-session-challenge.bin")))
        let wireChallenge = try ClusterSessionWireContract.decodeChallenge(challenge.payload, operation: opening.operation)
        let (epoch, purpose) = try ClusterEnrolledLinkHandshake.decodeOpening(opening.payload) { _ in }
        XCTAssertEqual(epoch.value, 2)
        XCTAssertEqual(purpose, .heartbeat)
        XCTAssertEqual(wireChallenge.operationUUID, opening.operation)
        XCTAssertEqual(challenge.operation, opening.operation)
        XCTAssertThrowsError(try ClusterSessionWireContract.decodeChallenge(challenge.payload, operation: UUID()))
        XCTAssertThrowsError(try ClusterSessionWireContract.decodeChallenge(challenge.payload))
        XCTAssertThrowsError(try ClusterHandshakeFrame.decodeTraced(Data(repeating: 0, count: ClusterHandshakeFrame.operationBytes)))
    }

    func testRestoreInventoryUsesItsDedicatedOpeningAndBoundedCanonicalMessages() throws {
        let root = corpus.appendingPathComponent("cluster-listener-wire-v1")
        func seed(_ name: String) throws -> Data { try Data(contentsOf: root.appendingPathComponent(name)) }

        let opening = try seed("session-opening-5.bin")
        let (epoch, purpose) = try ClusterEnrolledLinkHandshake.decodeOpening(opening) { _ in }
        XCTAssertEqual(epoch.value, 2)
        XCTAssertEqual(purpose, .restoreInventory)
        XCTAssertThrowsError(try ClusterEnrolledLinkHandshake.decodeOpening(opening) { _ in throw ClusterEnrolledLinkError.unauthorizedPeer })

        let requestBytes = try seed("restore-inventory-request.json")
        let replyBytes = try seed("restore-inventory-reply.json")
        let request = try ClusterRestoreInventoryWire.Request.decode(requestBytes)
        let reply = try ClusterRestoreInventoryWire.Reply.decode(replyBytes)
        XCTAssertEqual(reply.nonce, request.nonce)
        XCTAssertEqual(reply.page.request, request.scope)

        for (message, limit, decode) in [
            (requestBytes, ClusterRestoreInventoryWire.maximumRequestBytes, { bytes in _ = try ClusterRestoreInventoryWire.Request.decode(bytes) }),
            (replyBytes, ClusterRestoreInventoryWire.maximumReplyBytes, { bytes in _ = try ClusterRestoreInventoryWire.Reply.decode(bytes) }),
        ] as [(Data, Int, (Data) throws -> Void)] {
            XCTAssertThrowsError(try decode(message + Data([32]))) {
                XCTAssertEqual($0 as? ClusterRestoreInventoryError, .invalidPage)
            }
            XCTAssertThrowsError(try decode(message + Data(repeating: 32, count: limit - message.count + 1))) {
                XCTAssertEqual($0 as? ClusterRestoreInventoryError, .invalidPage)
            }
        }
    }

    func testReplyCorpusUsesCanonicalBoundedProductionDecoders() throws {
        let root = corpus.appendingPathComponent("cluster-listener-wire-v1")
        let replies: [(String, (Data) throws -> Void)] = [
            ("image-preparation-reply.json", { _ = try ClusterWorkerImagePullWire.decodeReply($0) }),
            ("accepted-generation-reply.json", { _ = try ClusterWorkerGenerationWire.decodeReply($0) }),
            ("lifecycle-plan-reply.json", { _ = try ClusterWorkerPlanSliceWire.decodeReply($0) }),
            ("lifecycle-execution-reply.json", { _ = try ClusterWorkerExecuteSliceWire.decodeReply($0) }),
            ("readiness-collection-reply.json", { _ = try ClusterWorkerReadinessCollectionWire.decodeReply($0) }),
            ("worker-events-reply.json", { _ = try ClusterWorkerEventsWire.decodeReply($0) }),
            ("rollout-planning-reply.json", { _ = try ClusterWorkerRollingUpdatePlanWire.decodeReply($0) }),
            ("rollout-execution-reply.json", { _ = try ClusterWorkerRollingUpdateExecuteWire.decodeReply($0) }),
        ]
        for (name, decode) in replies {
            let bytes = try Data(contentsOf: root.appendingPathComponent(name))
            XCTAssertNoThrow(try decode(bytes), name)
            XCTAssertThrowsError(try decode(bytes + Data([32])), name)
            XCTAssertThrowsError(try decode(Data(bytes.dropLast())), name)
        }
    }

    func testDERCorpusReachesEveryDecoder() throws {
        let root = corpus.appendingPathComponent("cluster-listener-der-v1")
        func seed(_ name: String) throws -> Data { try Data(contentsOf: root.appendingPathComponent(name)) }

        _ = try ClusterCertificateValidation.certificate(from: seed("certificate.der"))
        _ = try ClusterWorkerCertificateRequests.decodeRequest(seed("node-agent-server.csr.der"))
        _ = try ClusterWorkerCertificateRequests.decodeRequest(seed("node-agent-client.csr.der"))
        _ = try P256.Signing.ECDSASignature(derRepresentation: seed("proof-signature.der"))
    }

    func testListenerDecodersRejectTruncatedFramesAndNoncanonicalRecords() throws {
        let framed = try Data(contentsOf: corpus.appendingPathComponent("cluster-link-frame-v1/session.bin"))
        XCTAssertThrowsError(try ClusterLinkFrame.decodeSingleFrame(Data(framed.dropLast())))

        let wire = corpus.appendingPathComponent("cluster-listener-wire-v1")
        let opening = try Data(contentsOf: wire.appendingPathComponent("session-opening-2.bin"))
        XCTAssertThrowsError(try ClusterEnrolledLinkHandshake.decodeOpening(Data(opening.dropLast())) { _ in })

        let capacity = try Data(contentsOf: wire.appendingPathComponent("capacity-report.json"))
        XCTAssertThrowsError(try ClusterEnrolledHeartbeat.decodeCapacity(Data([0x20]) + capacity))
    }
}
