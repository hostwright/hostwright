import Foundation
import HostwrightControlPlane
import HostwrightState

enum ClusterWorkerRotationWire {
    static let selector = ClusterOperationSelector.workerRotation
    private static let maximumPayload = 300 * 1_024

    enum Action: Codable, Sendable {
        case prepare
        case stage(UUID, ClusterWorkerEnrollmentCertificates)
        case confirm(UUID)

        fileprivate func operationUUID(linkOperationUUID: UUID) -> UUID {
            switch self {
            case .prepare: linkOperationUUID
            case .stage(let id, _), .confirm(let id): id
            }
        }

        fileprivate var auditCommand: String {
            switch self {
            case .prepare: "prepare"
            case .stage: "stage"
            case .confirm: "confirm"
            }
        }
    }

    enum Outcome: Codable, Sendable {
        case prepared(ClusterWorkerCertificateRotationRequest)
        case staged(UUID)
        case confirmed(UUID)

        var auditResult: String {
            switch self {
            case .prepared: "prepared"
            case .staged: "staged"
            case .confirmed: "confirmed"
            }
        }
    }

    struct Request: Codable, Sendable {
        let id: UUID
        let clusterOperationUUID: UUID
        let action: Action

        func requireMatchingLink(_ linkOperationUUID: UUID) throws {
            guard clusterOperationUUID == action.operationUUID(linkOperationUUID: linkOperationUUID) else {
                throw ClusterEnrolledLinkError.invalidHandshake
            }
        }

        func auditRequest(worker: UUID, payload: Data) -> ClusterExecutionWireAudit.Request {
            .init(scope: .rotation, operation: clusterOperationUUID, request: id, worker: worker,
                  planSHA256: nil, command: action.auditCommand, payload: payload)
        }
    }

    struct Reply: Codable, Sendable {
        let id: UUID
        let clusterOperationUUID: UUID
        let outcome: Outcome

        func requireMatching(_ request: Request) throws {
            guard id == request.id, clusterOperationUUID == request.clusterOperationUUID else {
                throw ClusterEnrolledLinkError.invalidHandshake
            }
            switch (request.action, outcome) {
            case (.prepare, .prepared): return
            case (.stage(let expected, _), .staged(let id)), (.confirm(let expected), .confirmed(let id)):
                guard expected == id else { throw ClusterEnrolledLinkError.invalidHandshake }
            default: throw ClusterEnrolledLinkError.invalidHandshake
            }
        }
    }

    static func send(
        _ action: Action, linkOperationUUID: UUID, worker: UUID, audit: ClusterExecutionWireAudit?,
        open: (UUID) async throws -> ClusterOperationSelector.Opened
    ) async throws -> Outcome {
        let request = Request(id: UUID(), clusterOperationUUID: action.operationUUID(linkOperationUUID: linkOperationUUID), action: action)
        let payload = try ControlPlaneCanonicalJSON.encode(request)
        return try await ClusterExecutionWireAudit.run(audit, request: request.auditRequest(worker: worker, payload: payload), beginning: "issued") {
            let opened = try await open(request.clusterOperationUUID)
            let stream = opened.stream
            defer { stream.cancel() }
            try opened.authorize()
            try await stream.sendFrame(payload, maximumPayloadBytes: maximumPayload)
            try await stream.finishSending()
            let (reply, _) = try await receive(Reply.self, from: stream)
            try reply.requireMatching(request)
            try opened.authorize()
            return reply.outcome
        } outcome: { $0.auditResult }
    }

    static func serve(
        on stream: ClusterQUICStream, header: Data, session: ClusterLinkWorkerSession, purpose: ClusterEnrolledLinkHandshake.Purpose,
        rotation: ClusterWorkerCertificateRotation, localWorker: UUID, localMembershipEpoch: Int64,
        localServerSHA256: String, recorder: (any ControlSecurityAuditRecording)?
    ) async throws {
        _ = try await session.verifiedHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        let (request, payload) = try await readRequest(on: stream, header: header)
        let verified = try await session.verifiedControlPeerAndHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        guard let linkOperationUUID = await session.authenticatedOperationUUID else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        try request.requireMatchingLink(linkOperationUUID)
        let audit = recorder.map { ClusterExecutionWireAudit(recorder: $0, subject: verified.peer.identity.nodeID.rawValue, side: .worker) }
        let outcome = try await ClusterExecutionWireAudit.run(
            audit, request: request.auditRequest(worker: localWorker, payload: payload), beginning: "accepted"
        ) {
            try apply(request.action, purpose: purpose, rotation: rotation, authenticatedControl: verified.peer,
                      localMembershipEpoch: localMembershipEpoch, localServerSHA256: localServerSHA256)
        } outcome: { $0.auditResult }
        try await stream.sendFrame(
            ControlPlaneCanonicalJSON.encode(Reply(id: request.id, clusterOperationUUID: request.clusterOperationUUID, outcome: outcome)),
            maximumPayloadBytes: maximumPayload
        )
        try await stream.finishSending()
    }

    static func readRequest(on stream: ClusterQUICStream, header: Data) async throws -> (Request, Data) {
        try await selector.acknowledge(header, on: stream)
        let (request, bytes) = try await receive(Request.self, from: stream)
        try selector.requireOperation(request.clusterOperationUUID, in: header)
        return (request, bytes)
    }

    private static func apply(
        _ action: Action, purpose: ClusterEnrolledLinkHandshake.Purpose,
        rotation: ClusterWorkerCertificateRotation, authenticatedControl: ClusterCertificatePeer,
        localMembershipEpoch: Int64, localServerSHA256: String
    ) throws -> Outcome {
        switch action {
        case .prepare where purpose == .heartbeat:
            return .prepared(try rotation.request(expectedMembershipEpoch: localMembershipEpoch))
        case .stage(let id, let certificates) where purpose == .heartbeat:
            try rotation.stage(certificates, rotationUUID: id, authenticatedControl: authenticatedControl,
                               expectedMembershipEpoch: localMembershipEpoch)
            return .staged(id)
        case .confirm(let id) where purpose == .rotation:
            guard let proof = try rotation.pendingProofIdentity(role: .nodeAgentServer, rotationUUID: id),
                  proof.identity.credential.certificateSHA256 == localServerSHA256 else {
                throw ClusterEnrolledLinkError.unauthorizedPeer
            }
            try rotation.confirm(rotationUUID: id, authenticatedControl: authenticatedControl, expectedMembershipEpoch: localMembershipEpoch)
            return .confirmed(id)
        default:
            throw ClusterEnrolledLinkError.unauthorizedPeer
        }
    }

    private static func receive<Value: Codable>(_ type: Value.Type, from stream: ClusterQUICStream) async throws -> (Value, Data) {
        guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: maximumPayload),
              try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        return (try decode(type, bytes), bytes)
    }

    static func decode<Value: Codable>(_ type: Value.Type, _ bytes: Data) throws -> Value {
        try ClusterCanonicalWireJSON.decode(type, from: bytes, limit: maximumPayload)
    }
}
