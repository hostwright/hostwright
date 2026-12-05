import Foundation
import HostwrightControlPlane
import HostwrightState

enum ClusterWorkerRotationWire {
    static let marker = Data([44])
    private static let maximumPayload = 300 * 1_024

    enum Action: Codable, Sendable {
        case prepare
        case stage(UUID, ClusterWorkerEnrollmentCertificates)
        case confirm(UUID)
    }

    enum Outcome: Codable, Sendable {
        case prepared(ClusterWorkerCertificateRotationRequest)
        case staged(UUID)
        case confirmed(UUID)
    }

    struct Request: Codable, Sendable {
        let id: UUID
        let action: Action
    }

    struct Reply: Codable, Sendable {
        let id: UUID
        let outcome: Outcome
    }

    static func send(_ action: Action, on stream: ClusterQUICStream) async throws -> Outcome {
        let request = Request(id: UUID(), action: action)
        try await stream.sendFrame(marker, maximumPayloadBytes: 1)
        try await stream.sendFrame(ControlPlaneCanonicalJSON.encode(request), maximumPayloadBytes: maximumPayload)
        try await stream.finishSending()
        let reply = try await receive(Reply.self, from: stream)
        guard reply.id == request.id else { throw ClusterEnrolledLinkError.invalidHandshake }
        return reply.outcome
    }

    static func serve(
        on stream: ClusterQUICStream, session: ClusterLinkWorkerSession, purpose: ClusterEnrolledLinkHandshake.Purpose,
        rotation: ClusterWorkerCertificateRotation, localMembershipEpoch: Int64, localServerSHA256: String
    ) async throws {
        let request = try await receive(Request.self, from: stream)
        let verified = try await session.verifiedControlPeerAndHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        let outcome: Outcome
        switch request.action {
        case .prepare where purpose == .heartbeat:
            outcome = .prepared(try rotation.request(expectedMembershipEpoch: localMembershipEpoch))
        case .stage(let id, let certificates) where purpose == .heartbeat:
            try rotation.stage(certificates, rotationUUID: id, authenticatedControl: verified.peer,
                               expectedMembershipEpoch: localMembershipEpoch)
            outcome = .staged(id)
        case .confirm(let id) where purpose == .rotation:
            guard let proof = try rotation.pendingProofIdentity(role: .nodeAgentServer, rotationUUID: id),
                  proof.identity.credential.certificateSHA256 == localServerSHA256 else {
                throw ClusterEnrolledLinkError.unauthorizedPeer
            }
            try rotation.confirm(rotationUUID: id, authenticatedControl: verified.peer, expectedMembershipEpoch: localMembershipEpoch)
            outcome = .confirmed(id)
        default:
            throw ClusterEnrolledLinkError.unauthorizedPeer
        }
        try await stream.sendFrame(
            ControlPlaneCanonicalJSON.encode(Reply(id: request.id, outcome: outcome)), maximumPayloadBytes: maximumPayload
        )
        try await stream.finishSending()
    }

    private static func receive<Value: Codable>(_ type: Value.Type, from stream: ClusterQUICStream) async throws -> Value {
        guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: maximumPayload),
              try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        return try decode(type, bytes)
    }

    static func decode<Value: Codable>(_ type: Value.Type, _ bytes: Data) throws -> Value {
        guard (1...maximumPayload).contains(bytes.count) else { throw ClusterEnrolledLinkError.invalidHandshake }
        let decoded = try JSONDecoder().decode(type, from: bytes)
        guard try ControlPlaneCanonicalJSON.encode(decoded) == bytes else { throw ClusterEnrolledLinkError.invalidHandshake }
        return decoded
    }
}
