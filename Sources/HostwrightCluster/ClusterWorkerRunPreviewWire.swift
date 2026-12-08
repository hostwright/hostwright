import Foundation
import HostwrightControlPlane
import HostwrightCore
import HostwrightRuntime
import HostwrightState

package struct ClusterWorkerRunPreviewRequest: Codable, Sendable {
    package let requestUUID: UUID
    package let clusterUUID: UUID
    package let nodeUUID: UUID
    package let operationUUID: UUID
    package let baseOperationUUID: UUID
    package let assignment: ClusterAssignmentBinding
    package let service: String
    package let timeoutSeconds: Int
    package let controlRelease: String
    package let freshManifest: String?

    package init(clusterUUID: UUID, nodeUUID: UUID, operationUUID: UUID, baseOperationUUID: UUID,
                 assignment: ClusterAssignmentBinding, service: String, timeoutSeconds: Int, freshManifest: String? = nil) throws {
        requestUUID = UUID()
        self.clusterUUID = clusterUUID
        self.nodeUUID = nodeUUID
        self.operationUUID = operationUUID
        self.baseOperationUUID = baseOperationUUID
        self.assignment = assignment
        self.service = service
        self.timeoutSeconds = timeoutSeconds
        controlRelease = HostwrightIdentity.version
        self.freshManifest = freshManifest
        try validate()
    }

    func validate() throws {
        try ClusterNodeSessionMode(localRelease: HostwrightIdentity.version, peerRelease: controlRelease).require(.assignment)
        guard Set([clusterUUID, nodeUUID, operationUUID, baseOperationUUID, assignment.assignmentUUID, assignment.projectUUID]).count == 6,
              freshManifest.map({ (1...ClusterAssignmentRecoveryInputs.maximumManifestBytes).contains($0.utf8.count) }) ?? true,
              service.wholeMatch(of: /[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?/) != nil,
              ContainerizationHelperRunPayload.timeoutRange.contains(Int64(timeoutSeconds)) else { throw ClusterEnrolledLinkError.invalidHandshake }
    }
}

enum ClusterWorkerRunPreviewWire {
    static let selector = ClusterOperationSelector.runPreview
    private static let requestLimit = 4_096 + 6 * ClusterAssignmentRecoveryInputs.maximumManifestBytes
    private static let replyLimit = 768 * 1_024
    typealias Handler = @Sendable (
        ClusterWorkerRunPreviewRequest, ClusterSessionHandoff, @escaping @Sendable () throws -> Void
    ) async throws -> String

    struct Reply: Codable {
        let requestUUID: UUID
        let operationUUID: UUID
        let planJSON: String

        func validate(for request: ClusterWorkerRunPreviewRequest) throws {
            guard requestUUID == request.requestUUID, operationUUID == request.operationUUID,
                  (2...ClusterWorkerRunRequest.maximumPlanBytes).contains(planJSON.utf8.count) else {
                throw ClusterEnrolledLinkError.invalidHandshake
            }
        }
    }

    static func send(
        _ request: ClusterWorkerRunPreviewRequest, audit: ClusterExecutionWireAudit?, authorize: () throws -> Void,
        open: () async throws -> ClusterOperationSelector.Opened
    ) async throws -> String {
        try request.validate()
        let bytes = try ControlPlaneCanonicalJSON.encode(request)
        try authorize()
        let plan = try await ClusterExecutionWireAudit.run(audit, request: auditRequest(request, bytes: bytes), beginning: "issued") {
            let opened = try await open()
            let stream = opened.stream
            defer { stream.cancel() }
            try opened.authorize()
            try await stream.sendFrame(bytes, maximumPayloadBytes: requestLimit)
            try await stream.finishSending()
            guard let encoded = try await stream.receiveFrame(maximumPayloadBytes: replyLimit),
                  try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else { throw ClusterEnrolledLinkError.invalidHandshake }
            let reply = try decodeReply(encoded)
            try reply.validate(for: request)
            try opened.authorize()
            return reply.planJSON
        } outcome: { _ in "planned" }
        try authorize()
        return plan
    }

    static func serve(
        on stream: ClusterQUICStream, header: Data, link: ClusterQUICLink, session: ClusterLinkWorkerSession,
        recorder: (any ControlSecurityAuditRecording)?, handler: Handler
    ) async throws {
        _ = try await session.verifiedHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        try await selector.acknowledge(header, on: stream)
        guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: requestLimit),
              try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else { throw ClusterEnrolledLinkError.invalidHandshake }
        let request = try decodeRequest(bytes)
        try selector.requireOperation(request.operationUUID, in: header)
        let now = try ClusterEnrolledLinkHandshake.milliseconds()
        let handoff = try await session.verifiedHandoff(nowMilliseconds: now)
        guard handoff.clusterID == ClusterID(uuid: request.clusterUUID) else { throw ClusterEnrolledLinkError.unauthorizedPeer }
        let requireLive = try await session.handoffValidator(for: link, nowMilliseconds: now)
        try requireLive()
        let audit = recorder.map { ClusterExecutionWireAudit(recorder: $0, subject: handoff.nodeID.rawValue, side: .worker) }
        let reply = try await ClusterExecutionWireAudit.run(audit, request: auditRequest(request, bytes: bytes), beginning: "accepted") {
            try requireLive()
            let plan = try await handler(request, handoff, requireLive)
            let reply = Reply(requestUUID: request.requestUUID, operationUUID: request.operationUUID, planJSON: plan)
            try reply.validate(for: request)
            try requireLive()
            return reply
        } outcome: { _ in "planned" }
        let response = try ControlPlaneCanonicalJSON.encode(reply)
        try requireLive()
        try await stream.sendFrame(response, maximumPayloadBytes: replyLimit)
        try await stream.finishSending()
    }

    static func decodeRequest(_ bytes: Data) throws -> ClusterWorkerRunPreviewRequest {
        let request = try ClusterCanonicalWireJSON.decode(ClusterWorkerRunPreviewRequest.self, from: bytes, limit: requestLimit)
        try request.validate()
        return request
    }

    static func decodeReply(_ bytes: Data) throws -> Reply {
        try ClusterCanonicalWireJSON.decode(Reply.self, from: bytes, limit: replyLimit)
    }

    private static func auditRequest(_ request: ClusterWorkerRunPreviewRequest, bytes: Data) -> ClusterExecutionWireAudit.Request {
        .init(scope: .planning, operation: request.operationUUID, request: request.requestUUID, worker: request.nodeUUID,
              planSHA256: request.assignment.nodePlanSHA256, command: "run", payload: bytes)
    }
}

extension ClusterEnrolledHeartbeat.ControlSession {
    package func previewRun(
        _ request: ClusterWorkerRunPreviewRequest, timeout: Duration, recorder: (any ControlSecurityAuditRecording)? = nil,
        subject: String? = nil, authorize: @escaping @Sendable () throws -> Void
    ) async throws -> String {
        guard worker.identity.nodeID == ClusterNodeID(uuid: request.nodeUUID),
              worker.identity.clusterID == ClusterID(uuid: request.clusterUUID) else { throw ClusterEnrolledLinkError.unauthorizedPeer }
        return try await withQUICTimeout(timeout) {
            let requireCurrent: @Sendable () throws -> Void = {
                try requireUnfenced()
                try authorize()
            }
            let audit = recorder.flatMap { recorder in
                subject.map { ClusterExecutionWireAudit(recorder: recorder, subject: $0, side: .control) }
            }
            return try await ClusterWorkerRunPreviewWire.send(request, audit: audit, authorize: requireCurrent) {
                try await openOperationStream(.runPreview, operation: request.operationUUID, priority: .control, authorize: requireCurrent)
            }
        }
    }
}
