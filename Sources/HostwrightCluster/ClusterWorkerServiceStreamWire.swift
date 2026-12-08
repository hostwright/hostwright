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
            let audit = recorder.map {
                ClusterExecutionWireAudit(recorder: $0, subject: request.sourceNodeUUID.uuidString.lowercased(), side: .control)
            }
            try requireUnfenced()
            try authorize()
            return try await ClusterWorkerServiceStreamWire.open(request, audit: audit) {
                try await openOperationStream(.workerService, operation: request.target.operationUUID, authorize: authorize)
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
    static let selector = ClusterOperationSelector.workerService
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

    static func decodeRequest(_ bytes: Data, selector: Data) throws -> ClusterWorkerServiceStreamRequest {
        let request = try decodeRequest(bytes)
        try Self.selector.requireOperation(request.target.operationUUID, in: selector)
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
        _ request: ClusterWorkerServiceStreamRequest, audit: ClusterExecutionWireAudit?,
        negotiate: () async throws -> ClusterOperationSelector.Opened
    ) async throws -> ClusterQUICStream {
        try request.validate()
        let bytes = try ControlPlaneCanonicalJSON.encode(request)
        var stream: ClusterQUICStream?
        do {
            let opened = try await ClusterExecutionWireAudit.run(audit, request: auditRequest(request, bytes: bytes), beginning: "issued") {
                let opened = try await negotiate()
                stream = opened.stream
                try opened.authorize()
                try await opened.stream.sendFrame(bytes, maximumPayloadBytes: maximumRequestBytes)
                guard let response = try await opened.stream.receiveFrame(maximumPayloadBytes: maximumReplyBytes),
                      let reply = try? decodeReply(response),
                      reply == Reply(request: request, bytes: bytes) else {
                    throw ClusterEnrolledLinkError.invalidHandshake
                }
                try opened.authorize()
                return opened
            } outcome: { _ in "opened" }
            try opened.authorize()
            if opened.traced {
                try await opened.stream.traceServicePayload(operation: request.target.operationUUID)
            }
            try opened.authorize()
            return opened.stream
        } catch {
            stream?.cancel()
            throw error
        }
    }

    static func serve(
        on stream: ClusterQUICStream, selector: Data, link: ClusterQUICLink, session: ClusterLinkWorkerSession, timeout: Duration,
        recorder: (any ControlSecurityAuditRecording)?, handler: @escaping ClusterEnrolledHeartbeat.ServiceHandler
    ) async throws {
        let now = try ClusterEnrolledLinkHandshake.milliseconds()
        let handoff = try await session.verifiedHandoff(nowMilliseconds: now)
        let requireLiveSession = try await session.handoffValidator(for: link, nowMilliseconds: now)
        let (bytes, request) = try await withQUICTimeout(timeout) {
            try requireLiveSession()
            try await Self.selector.acknowledge(selector, on: stream)
            guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: maximumRequestBytes) else {
                throw ClusterEnrolledLinkError.invalidHandshake
            }
            return (bytes, try decodeRequest(bytes, selector: selector))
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
        if selector != Self.selector.legacy {
            try await stream.traceServicePayload(operation: request.target.operationUUID)
        }
        try requireLiveSession()
        try await forward(stream)
    }
}
