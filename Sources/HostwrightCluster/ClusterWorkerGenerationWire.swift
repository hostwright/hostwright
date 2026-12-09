import Foundation
import HostwrightControlPlane
import HostwrightCore
import HostwrightState

package struct ClusterWorkerGenerationRequest: Codable, Sendable {
    package let requestUUID: UUID
    package let targetNodeUUID: UUID
    package let projectUUID: UUID
    package let clusterOperationUUID: UUID
    package let controlRelease: String

    package init(targetNodeUUID: UUID, projectUUID: UUID, clusterOperationUUID: UUID, controlRelease: String = HostwrightIdentity.version) {
        requestUUID = UUID()
        self.targetNodeUUID = targetNodeUUID
        self.projectUUID = projectUUID
        self.clusterOperationUUID = clusterOperationUUID
        self.controlRelease = controlRelease
    }

    fileprivate func requireCompatibleRelease() throws {
        try ClusterNodeSessionMode(localRelease: HostwrightIdentity.version, peerRelease: controlRelease).require(.assignment)
    }
}

enum ClusterWorkerGenerationWire {
    static let selector = ClusterOperationSelector.acceptedGeneration
    private static let maximumBytes = 2_048
    typealias Handler = @Sendable (ClusterWorkerGenerationRequest, ClusterSessionHandoff) async throws -> ClusterWorkerAcceptedGeneration?

    struct Reply: Codable {
        let requestUUID: UUID
        let clusterOperationUUID: UUID
        let report: ClusterWorkerAcceptedGeneration?

        func validate(for request: ClusterWorkerGenerationRequest) throws {
            guard requestUUID == request.requestUUID, clusterOperationUUID == request.clusterOperationUUID,
                  report?.projectUUID == request.projectUUID || report == nil else {
                throw ClusterEnrolledLinkError.invalidHandshake
            }
        }
    }

    private static func auditRequest(_ request: ClusterWorkerGenerationRequest, payload: Data) -> ClusterExecutionWireAudit.Request {
        .init(scope: .assignment, operation: request.clusterOperationUUID, request: request.requestUUID, worker: request.targetNodeUUID,
              planSHA256: nil, command: "generation", payload: payload)
    }

    static func send(
        _ request: ClusterWorkerGenerationRequest, audit: ClusterExecutionWireAudit?,
        authorize: () throws -> Void, open: () async throws -> ClusterOperationSelector.Opened
    ) async throws -> ClusterWorkerAcceptedGeneration? {
        try request.requireCompatibleRelease()
        let payload = try ControlPlaneCanonicalJSON.encode(request)
        try authorize()
        let report = try await ClusterExecutionWireAudit.run(audit, request: auditRequest(request, payload: payload), beginning: "issued") {
            let opened = try await open()
            let stream = opened.stream
            defer { stream.cancel() }
            try opened.authorize()
            try await stream.sendFrame(payload, maximumPayloadBytes: maximumBytes)
            try await stream.finishSending()
            guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: maximumBytes),
                  try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else {
                throw ClusterEnrolledLinkError.invalidHandshake
            }
            let reply = try decodeReply(bytes)
            try reply.validate(for: request)
            try opened.authorize()
            return reply.report
        } outcome: { $0 == nil ? "absent" : "observed" }
        try authorize()
        return report
    }

    static func decodeReply(_ bytes: Data) throws -> Reply {
        try ClusterCanonicalWireJSON.decode(Reply.self, from: bytes, limit: maximumBytes)
    }

    static func decodeRequest(_ bytes: Data) throws -> ClusterWorkerGenerationRequest {
        let request = try ClusterCanonicalWireJSON.decode(ClusterWorkerGenerationRequest.self, from: bytes, limit: maximumBytes)
        try request.requireCompatibleRelease()
        return request
    }

    static func serve(
        on stream: ClusterQUICStream, header: Data, link: ClusterQUICLink, session: ClusterLinkWorkerSession,
        recorder: (any ControlSecurityAuditRecording)?, handler: Handler
    ) async throws {
        _ = try await session.verifiedHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        try await selector.acknowledge(header, on: stream)
        guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: maximumBytes),
              try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        let request = try decodeRequest(bytes)
        try selector.requireOperation(request.clusterOperationUUID, in: header)
        let now = try ClusterEnrolledLinkHandshake.milliseconds()
        let handoff = try await session.verifiedHandoff(nowMilliseconds: now)
        let requireLive = try await session.handoffValidator(for: link, nowMilliseconds: now)
        try requireLive()
        let audit = recorder.map { ClusterExecutionWireAudit(recorder: $0, subject: handoff.nodeID.rawValue, side: .worker) }
        let reply = try await ClusterExecutionWireAudit.run(audit, request: auditRequest(request, payload: bytes), beginning: "accepted") {
            let reply = Reply(requestUUID: request.requestUUID, clusterOperationUUID: request.clusterOperationUUID,
                              report: try await handler(request, handoff))
            try reply.validate(for: request)
            try requireLive()
            return reply
        } outcome: { $0.report == nil ? "absent" : "observed" }
        let response = try ControlPlaneCanonicalJSON.encode(reply)
        try requireLive()
        try await stream.sendFrame(response, maximumPayloadBytes: maximumBytes)
        try await stream.finishSending()
    }
}

extension ClusterEnrolledHeartbeat.ControlSession {
    package func acceptedGeneration(
        _ request: ClusterWorkerGenerationRequest, timeout: Duration,
        recorder: (any ControlSecurityAuditRecording)? = nil, subject: String? = nil,
        authorize: @escaping @Sendable () throws -> Void = {}
    ) async throws -> ClusterWorkerAcceptedGeneration? {
        guard worker.identity.nodeID == ClusterNodeID(uuid: request.targetNodeUUID) else {
            throw ClusterEnrolledLinkError.unauthorizedPeer
        }
        return try await withQUICTimeout(timeout) {
            let requireCurrent: @Sendable () throws -> Void = {
                try requireOperationalWorker()
                try authorize()
            }
            let audit = recorder.flatMap { recorder in
                subject.map { ClusterExecutionWireAudit(recorder: recorder, subject: $0, side: .control) }
            }
            return try await ClusterWorkerGenerationWire.send(request, audit: audit, authorize: requireCurrent) {
                try await openOperationStream(.acceptedGeneration, operation: request.clusterOperationUUID, priority: .control, authorize: requireCurrent)
            }
        }
    }
}
