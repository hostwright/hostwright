import CryptoKit
import Foundation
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
