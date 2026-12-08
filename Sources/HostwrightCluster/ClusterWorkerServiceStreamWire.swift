import CryptoKit
import Foundation
import HostwrightControlPlane

extension ClusterEnrolledHeartbeat.ControlSession {
    package func openServiceStream(
        _ request: ClusterWorkerServiceStreamRequest, timeout: Duration,
        recorder: (any ControlSecurityAuditRecording)? = nil,
        authorize: @escaping @Sendable () throws -> Void
    ) async throws -> ClusterQUICStream {
        guard worker.identity.nodeID == ClusterNodeID(uuid: request.target.targetNodeUUID) else {
            throw ClusterEnrolledLinkError.unauthorizedPeer
        }
        return try await withQUICTimeout(timeout) {
            let stream = try await openStream(priority: .bulk)
            do {
                let audit = recorder.map {
                    ClusterExecutionWireAudit(recorder: $0, subject: request.sourceNodeUUID.uuidString.lowercased(), side: .control)
                }
                try await ClusterWorkerServiceStreamWire.open(request, on: stream, audit: audit) {
                    try requireUnfenced()
                    try authorize()
                }
                return stream
            } catch {
                stream.cancel()
                throw error
            }
        }
    }
}

package struct ClusterWorkerServiceStreamRequest: Codable, Sendable {
    package let sourceNodeUUID: UUID
    package let target: ClusterWorkerReadinessCollection
    package let serviceName: String
    package let port: UInt16

    package init(sourceNodeUUID: UUID, target: ClusterWorkerReadinessCollection, serviceName: String, port: UInt16) throws {
        self.sourceNodeUUID = sourceNodeUUID
        self.target = target
        self.serviceName = serviceName
        self.port = port
        try validate()
    }

    fileprivate func validate() throws {
        guard port > 0, serviceName.utf8.count <= 63, serviceName.wholeMatch(of: /[a-z0-9][a-z0-9-]{0,62}/) != nil else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        guard target.targets.count == 1, sourceNodeUUID != target.targetNodeUUID else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        try target.validate()
    }
}

enum ClusterWorkerServiceStreamWire {
    static let marker = Data([53])
    private static let maximumRequestBytes = 4_096
    private static let maximumReplyBytes = 512

    struct Reply: Codable, Equatable {
        let requestUUID: UUID
        let clusterOperationUUID: UUID
        let requestDigest: Data

        init(request: ClusterWorkerServiceStreamRequest, bytes: Data) {
            requestUUID = request.target.requestUUID
            clusterOperationUUID = request.target.operationUUID
            requestDigest = Data(SHA256.hash(data: bytes))
        }
    }

    static func decodeRequest(_ bytes: Data) throws -> ClusterWorkerServiceStreamRequest {
        guard (1...maximumRequestBytes).contains(bytes.count) else { throw ClusterEnrolledLinkError.invalidHandshake }
        let request = try JSONDecoder().decode(ClusterWorkerServiceStreamRequest.self, from: bytes)
        try request.validate()
        guard try ControlPlaneCanonicalJSON.encode(request) == bytes else { throw ClusterEnrolledLinkError.invalidHandshake }
        return request
    }

    static func decodeReply(_ bytes: Data) throws -> Reply {
        guard (1...maximumReplyBytes).contains(bytes.count) else { throw ClusterEnrolledLinkError.invalidHandshake }
        let reply = try JSONDecoder().decode(Reply.self, from: bytes)
        guard try ControlPlaneCanonicalJSON.encode(reply) == bytes else { throw ClusterEnrolledLinkError.invalidHandshake }
        return reply
    }

    private static func auditRequest(_ request: ClusterWorkerServiceStreamRequest, bytes: Data) -> ClusterExecutionWireAudit.Request {
        .init(scope: .link, operation: request.target.operationUUID, request: request.target.requestUUID,
              worker: request.target.targetNodeUUID, planSHA256: request.target.binding.nodePlanSHA256,
              command: "service-open", payload: bytes)
    }

    static func open(
        _ request: ClusterWorkerServiceStreamRequest, on stream: ClusterQUICStream, audit: ClusterExecutionWireAudit?,
        authorize: @Sendable () throws -> Void
    ) async throws {
        try request.validate()
        let bytes = try ControlPlaneCanonicalJSON.encode(request)
        try authorize()
        try await ClusterExecutionWireAudit.run(audit, request: auditRequest(request, bytes: bytes), beginning: "issued") {
            try authorize()
            try await stream.sendFrame(marker, maximumPayloadBytes: 1)
            try authorize()
            try await stream.sendFrame(bytes, maximumPayloadBytes: maximumRequestBytes)
            guard let response = try await stream.receiveFrame(maximumPayloadBytes: maximumReplyBytes),
                  let reply = try? decodeReply(response),
                  reply == Reply(request: request, bytes: bytes) else {
                throw ClusterEnrolledLinkError.invalidHandshake
            }
            try authorize()
        } outcome: { _ in "opened" }
        try authorize()
    }

    static func serve(
        on stream: ClusterQUICStream, link: ClusterQUICLink, session: ClusterLinkWorkerSession, timeout: Duration,
        recorder: (any ControlSecurityAuditRecording)?, handler: @escaping ClusterEnrolledHeartbeat.ServiceHandler
    ) async throws {
        let now = try ClusterEnrolledLinkHandshake.milliseconds()
        let handoff = try await session.verifiedHandoff(nowMilliseconds: now)
        let requireLiveSession = try await session.handoffValidator(for: link, nowMilliseconds: now)
        let (bytes, request) = try await withQUICTimeout(timeout) {
            guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: maximumRequestBytes) else {
                throw ClusterEnrolledLinkError.invalidHandshake
            }
            return (bytes, try decodeRequest(bytes))
        }
        try requireLiveSession()
        let audit = recorder.map { ClusterExecutionWireAudit(recorder: $0, subject: handoff.nodeID.rawValue, side: .worker) }
        let forward = try await ClusterExecutionWireAudit.run(audit, request: auditRequest(request, bytes: bytes), beginning: "accepted") {
            let forward = try await withQUICTimeout(timeout) {
                try requireLiveSession()
                return try await handler(request, handoff, requireLiveSession)
            }
            try requireLiveSession()
            return forward
        } outcome: { _ in "opened" }
        let reply = try ControlPlaneCanonicalJSON.encode(Reply(request: request, bytes: bytes))
        try await withQUICTimeout(timeout) {
            try requireLiveSession()
            try await stream.sendFrame(reply, maximumPayloadBytes: maximumReplyBytes)
        }
        try requireLiveSession()
        try await forward(stream)
    }
}
