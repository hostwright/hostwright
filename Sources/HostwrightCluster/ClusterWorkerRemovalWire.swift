import CryptoKit
import Foundation
import HostwrightControlPlane
import HostwrightState
import Synchronization

package final class ClusterWorkerRemovalHandler: Sendable {
    private let reset: ClusterWorkerReset
    private let runtime: ClusterWorkerReset.RuntimeResolver
    private let acknowledgements = Mutex(0)

    package init(reset: ClusterWorkerReset, runtime: @escaping ClusterWorkerReset.RuntimeResolver) {
        self.reset = reset
        self.runtime = runtime
    }

    package var isAcknowledging: Bool { acknowledgements.withLock { $0 > 0 } }

    fileprivate func acknowledge(
        _ intent: ClusterWorkerRemovalIntent, control: ClusterCertificatePeer,
        deliver: (ClusterWorkerResetRepository.Reset) async throws -> Void
    ) async throws {
        acknowledgements.withLock { $0 += 1 }
        defer { acknowledgements.withLock { $0 -= 1 } }
        let staged = try reset.stageRemoval(intent, authenticatedControl: control, lockWaitMilliseconds: 1_500)
        try await deliver(staged)
    }

    package func resumePending() async throws {
        _ = try await reset.resumePending(runtime: runtime)
    }
}

enum ClusterWorkerRemovalWire {
    static let request = Data([43])
    private static let maximumBytes = 4_096

    struct Acknowledgement: Codable, Equatable, Sendable {
        let removalUUID: UUID
        let proofSHA256: String
    }

    static func deliver(_ intent: ClusterWorkerRemovalIntent, on stream: ClusterQUICStream) async throws {
        let payload = try ControlPlaneCanonicalJSON.encode(intent)
        let expected = acknowledgement(intent, payload: payload)
        try await stream.sendFrame(request, maximumPayloadBytes: 1)
        try await stream.sendFrame(payload, maximumPayloadBytes: maximumBytes)
        try await stream.finishSending()
        guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: maximumBytes),
              try await stream.receiveFrame(maximumPayloadBytes: 1) == nil,
              try decode(Acknowledgement.self, bytes) == expected else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
    }

    static func receive(
        on stream: ClusterQUICStream, link: ClusterQUICLink, session: ClusterLinkWorkerSession, handler: ClusterWorkerRemovalHandler
    ) async throws {
        guard let payload = try await stream.receiveFrame(maximumPayloadBytes: maximumBytes),
              try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        let intent = try decodeIntent(payload)
        let verified = try await session.verifiedControlPeerAndHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        guard let previousEpoch = UInt64(exactly: intent.previousEpoch),
              verified.handoff.membershipEpoch.value <= previousEpoch else {
            throw ClusterEnrolledLinkError.unauthorizedPeer
        }
        let reply = acknowledgement(intent, payload: payload)
        try await handler.acknowledge(intent, control: verified.peer) { staged in
            defer { link.cancel() }
            guard staged.id == reply.removalUUID, staged.removalProofSHA256 == reply.proofSHA256 else {
                throw ClusterEnrolledLinkError.unauthorizedPeer
            }
            try await stream.sendFrame(ControlPlaneCanonicalJSON.encode(reply), maximumPayloadBytes: maximumBytes)
            try await stream.finishSending()
            await link.waitForShutdown()
        }
    }

    private static func acknowledgement(_ intent: ClusterWorkerRemovalIntent, payload: Data) -> Acknowledgement {
        let digest = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        return Acknowledgement(removalUUID: intent.id, proofSHA256: digest)
    }

    static func decodeIntent(_ bytes: Data) throws -> ClusterWorkerRemovalIntent {
        let intent = try decode(ClusterWorkerRemovalIntent.self, bytes)
        try intent.validate()
        return intent
    }

    static func decode<T: Codable>(_ type: T.Type, _ bytes: Data) throws -> T {
        guard (1...maximumBytes).contains(bytes.count) else { throw ClusterEnrolledLinkError.invalidHandshake }
        let value = try JSONDecoder().decode(type, from: bytes)
        guard try ControlPlaneCanonicalJSON.encode(value) == bytes else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        return value
    }
}
