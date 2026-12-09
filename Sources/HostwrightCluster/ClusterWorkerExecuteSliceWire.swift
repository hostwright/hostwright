import Foundation
import HostwrightControlPlane
import HostwrightCore
import HostwrightState

package struct ClusterWorkerExecuteSliceResult: Codable, Equatable, Sendable {
    package enum Status: String, Codable, Sendable {
        case succeeded, alreadySucceeded, compensated, interrupted, safeHold
    }

    package let status: Status
    package let operationUUID: UUID
    package let nodePlanSHA256: String
    package let waitingPlacementID: UUID?

    package init(status: Status, operationUUID: UUID, nodePlanSHA256: String, waitingPlacementID: UUID? = nil) {
        self.status = status
        self.operationUUID = operationUUID
        self.nodePlanSHA256 = nodePlanSHA256
        self.waitingPlacementID = waitingPlacementID
    }
}

enum ClusterWorkerExecuteSliceWire {
    static let selector = ClusterOperationSelector.executeSlice
    private static let maximumResponseBytes = 1_024

    struct Request: Codable {
        let slice: ClusterWorkerPlanSliceRequest
        let confirmation: String

        func validate() throws {
            try slice.validate()
            guard confirmation.wholeMatch(of: /[0-9a-f]{64}/) != nil,
                  slice.down == nil || slice.down?.wave != nil,
                  slice.binding.map({ $0.nodePlanSHA256 == confirmation }) ?? true else {
                throw ClusterEnrolledLinkError.invalidHandshake
            }
        }
    }

    struct Reply: Codable {
        let requestUUID: UUID
        let result: ClusterWorkerExecuteSliceResult
    }

    private static func auditRequest(_ request: Request, bytes: Data) -> ClusterExecutionWireAudit.Request {
        let slice = request.slice
        return .init(scope: .assignment, operation: slice.operationUUID, request: slice.requestUUID,
            worker: slice.targetNodeUUID, planSHA256: request.confirmation, command: slice.command.rawValue, payload: bytes)
    }

    typealias Handler = @Sendable (
        ClusterWorkerPlanSliceRequest, String, ClusterSessionHandoff, @escaping @Sendable () throws -> Void
    ) async throws -> ClusterWorkerExecuteSliceResult

    static func send(
        _ slice: ClusterWorkerPlanSliceRequest, confirmation: String, audit: ClusterExecutionWireAudit?,
        authorize: () throws -> Void, open: () async throws -> ClusterOperationSelector.Opened
    ) async throws -> ClusterWorkerExecuteSliceResult {
        let request = Request(slice: audit == nil ? slice : slice.executionAttempt(), confirmation: confirmation)
        try request.validate()
        let encoded = try ControlPlaneCanonicalJSON.encode(request)
        try authorize()
        return try await ClusterExecutionWireAudit.run(audit, request: auditRequest(request, bytes: encoded), beginning: "issued") {
            let opened = try await open()
            let stream = opened.stream
            defer { stream.cancel() }
            try opened.authorize()
            try await stream.sendFrame(encoded, maximumPayloadBytes: ClusterLinkFrame.maximumPayloadBytes)
            try await stream.finishSending()
            guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: maximumResponseBytes),
                  try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else {
                throw ClusterEnrolledLinkError.invalidHandshake
            }
            let reply = try decodeReply(bytes)
            guard reply.requestUUID == request.slice.requestUUID, reply.result.operationUUID == slice.operationUUID,
                  reply.result.nodePlanSHA256 == confirmation,
                  reply.result.waitingPlacementID == nil || reply.result.status == .interrupted else {
                throw ClusterEnrolledLinkError.invalidHandshake
            }
            try opened.authorizeReply()
            return reply.result
        } outcome: { $0.status.rawValue }
    }

    static func decodeReply(_ bytes: Data) throws -> Reply {
        try ClusterCanonicalWireJSON.decode(Reply.self, from: bytes, limit: maximumResponseBytes)
    }

    static func decodeRequest(_ bytes: Data) throws -> Request {
        let request = try ClusterCanonicalWireJSON.decode(Request.self, from: bytes, limit: ClusterLinkFrame.maximumPayloadBytes)
        try request.validate()
        try ClusterNodeSessionMode(localRelease: HostwrightIdentity.version, peerRelease: request.slice.controlRelease).require(.assignment)
        return request
    }

    static func serve(on stream: ClusterQUICStream, header: Data, link: ClusterQUICLink, session: ClusterLinkWorkerSession,
                      recorder: (any ControlSecurityAuditRecording)?, handler: Handler) async throws {
        _ = try await session.verifiedHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        try await selector.acknowledge(header, on: stream)
        guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: ClusterLinkFrame.maximumPayloadBytes),
              try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        let request = try decodeRequest(bytes)
        try selector.requireOperation(request.slice.operationUUID, in: header)
        let now = try ClusterEnrolledLinkHandshake.milliseconds()
        let handoff = try await session.verifiedHandoff(nowMilliseconds: now)
        let requireLiveSession = try await session.handoffValidator(for: link, nowMilliseconds: now)
        try requireLiveSession()
        let audit = recorder.map { ClusterExecutionWireAudit(recorder: $0, subject: handoff.nodeID.rawValue, side: .worker) }
        let result = try await ClusterExecutionWireAudit.run(audit, request: auditRequest(request, bytes: bytes), beginning: "accepted") {
            let result = try await handler(request.slice, request.confirmation, handoff, requireLiveSession)
            try requireLiveSession()
            guard result.operationUUID == request.slice.operationUUID, result.nodePlanSHA256 == request.confirmation,
                  result.waitingPlacementID == nil || result.status == .interrupted else {
                throw ClusterEnrolledLinkError.invalidHandshake
            }
            return result
        } outcome: { $0.status.rawValue }
        try await stream.sendFrame(
            ControlPlaneCanonicalJSON.encode(Reply(requestUUID: request.slice.requestUUID, result: result)),
            maximumPayloadBytes: maximumResponseBytes
        )
        try await stream.finishSending()
    }
}

extension ClusterEnrolledHeartbeat.ControlSession {
    package func executeSlice(
        _ request: ClusterWorkerPlanSliceRequest, confirmation: String, timeout: Duration,
        recorder: (any ControlSecurityAuditRecording)? = nil, subject: String? = nil,
        authorizeReply: (@Sendable () throws -> Void)? = nil, authorize: @escaping @Sendable () throws -> Void = {}
    ) async throws -> ClusterWorkerExecuteSliceResult {
        guard worker.identity.nodeID == ClusterNodeID(uuid: request.targetNodeUUID) else {
            throw ClusterEnrolledLinkError.unauthorizedPeer
        }
        return try await withQUICTimeout(timeout) {
            let requireCurrent: @Sendable () throws -> Void = {
                try requireUnfenced()
                try authorize()
            }
            let audit = recorder.flatMap { recorder in
                subject.map { ClusterExecutionWireAudit(recorder: recorder, subject: $0, side: .control) }
            }
            return try await ClusterWorkerExecuteSliceWire.send(request, confirmation: confirmation, audit: audit, authorize: requireCurrent) {
                try await openOperationStream(.executeSlice, operation: request.operationUUID, priority: .control,
                                              authorizeReply: authorizeReply, authorize: requireCurrent)
            }
        }
    }
}
