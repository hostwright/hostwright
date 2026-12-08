import Foundation
import HostwrightControlPlane
import HostwrightCore
import HostwrightState

package struct ClusterWorkerRollingUpdateExecuteRequest: Codable, Sendable {
    package enum Intent: String, Codable, Sendable { case verifyUnopenedExpiry, resumeOpened }

    package private(set) var requestUUID: UUID
    package let authorization: ClusterWorkerRolloutPreparation.Authorization
    package let controlRelease: String
    package let intent: Intent?

    package init(_ authorization: ClusterWorkerRolloutPreparation.Authorization, intent: Intent? = nil) throws {
        requestUUID = UUID()
        self.authorization = authorization
        controlRelease = HostwrightIdentity.version
        self.intent = intent
        try validate()
    }

    func wireAttempt() -> Self {
        var attempt = self
        attempt.requestUUID = UUID()
        return attempt
    }

    func validate() throws {
        try authorization.validate()
        try ClusterNodeSessionMode(localRelease: HostwrightIdentity.version, peerRelease: controlRelease).require(.assignment)
    }
}

package struct ClusterWorkerRollingUpdateExecuteResult: Codable, Equatable, Sendable {
    package struct Completion: Codable, Equatable, Sendable {
        package let retirement: ClusterWorkerRolloutPreparationRepository.Retirement
        package let fact: ClusterDependencyFact

        package init(retirement: ClusterWorkerRolloutPreparationRepository.Retirement, fact: ClusterDependencyFact) {
            self.retirement = retirement
            self.fact = fact
        }
    }

    package enum Status: String, Codable, Sendable { case completed, held, expiredUnopened }

    package let status: Status
    package let completion: Completion?
    package let unopenedExpiry: ClusterWorkerRolloutPreparationRepository.UnopenedExpiry?

    package init(
        status: Status, completion: Completion? = nil, unopenedExpiry: ClusterWorkerRolloutPreparationRepository.UnopenedExpiry? = nil
    ) {
        self.status = status
        self.completion = completion
        self.unopenedExpiry = unopenedExpiry
    }

    func validate(for request: ClusterWorkerRollingUpdateExecuteRequest) throws {
        guard (status == .completed) == (completion != nil), (status == .expiredUnopened) == (unopenedExpiry != nil) else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        guard request.intent != .verifyUnopenedExpiry || completion == nil else { throw ClusterEnrolledLinkError.invalidHandshake }
        try unopenedExpiry?.requireMatches(request.authorization)
        guard let completion else { return }
        let dispatch = request.authorization.dispatch
        let retirement = completion.retirement
        try completion.fact.requireValid()
        guard dispatch.matchesReadyReplacement(completion.fact),
              retirement.predecessorResourceUUID == dispatch.previousResourceUUID,
              retirement.candidate.ownership.resourceUUID == dispatch.replacementResourceUUID.uuidString.lowercased(),
              retirement.candidate.ownership.projectUUID == dispatch.permit.assignment.projectUUID.uuidString.lowercased(),
              retirement.candidate.ownership.fencingToken == dispatch.permit.assignment.fencingToken.uuidString.lowercased(),
              retirement.retiredAtMilliseconds >= dispatch.authorizedAtMilliseconds,
              completion.fact.observedAtMilliseconds >= retirement.retiredAtMilliseconds else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
    }
}

enum ClusterWorkerRollingUpdateExecuteWire {
    static let selector = ClusterOperationSelector.rolloutExecution
    private static let requestLimit = 16_384
    private static let replyLimit = 8_192

    typealias Handler = @Sendable (
        ClusterWorkerRollingUpdateExecuteRequest, ClusterSessionHandoff, @escaping @Sendable () throws -> Void
    ) async throws -> ClusterWorkerRollingUpdateExecuteResult

    struct Reply: Codable {
        let requestUUID: UUID
        let clusterOperationUUID: UUID
        let result: ClusterWorkerRollingUpdateExecuteResult
    }

    private static func auditRequest(
        _ request: ClusterWorkerRollingUpdateExecuteRequest, payload: Data
    ) -> ClusterExecutionWireAudit.Request {
        let permit = request.authorization.dispatch.permit
        return .init(scope: .rollout, operation: permit.operationUUID, request: request.requestUUID, worker: permit.target.nodeUUID,
                     planSHA256: request.authorization.planSHA256, command: request.intent?.rawValue ?? "execute", payload: payload)
    }

    static func send(
        _ request: ClusterWorkerRollingUpdateExecuteRequest, audit: ClusterExecutionWireAudit?,
        authorize: () throws -> Void, authorizeReply: () throws -> Void, open: () async throws -> ClusterOperationSelector.Opened
    ) async throws -> ClusterWorkerRollingUpdateExecuteResult {
        try request.validate()
        let payload = try ControlPlaneCanonicalJSON.encode(request)
        try authorize()
        let result = try await ClusterExecutionWireAudit.run(audit, request: auditRequest(request, payload: payload), beginning: "issued") {
            let opened = try await open()
            let stream = opened.stream
            defer { stream.cancel() }
            try opened.authorize()
            try await stream.sendFrame(payload, maximumPayloadBytes: requestLimit)
            try await stream.finishSending()
            guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: replyLimit),
                  try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else { throw ClusterEnrolledLinkError.invalidHandshake }
            let reply = try decodeReply(bytes)
            guard reply.requestUUID == request.requestUUID,
                  reply.clusterOperationUUID == request.authorization.dispatch.permit.operationUUID else {
                throw ClusterEnrolledLinkError.invalidHandshake
            }
            try reply.result.validate(for: request)
            try authorizeReply()
            return reply.result
        } outcome: { $0.status.rawValue }
        try authorizeReply()
        return result
    }

    static func decodeReply(_ bytes: Data) throws -> Reply {
        try ClusterCanonicalWireJSON.decode(Reply.self, from: bytes, limit: replyLimit)
    }

    static func decodeRequest(_ bytes: Data) throws -> ClusterWorkerRollingUpdateExecuteRequest {
        let request = try ClusterCanonicalWireJSON.decode(ClusterWorkerRollingUpdateExecuteRequest.self, from: bytes, limit: requestLimit)
        try request.validate()
        return request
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
        try selector.requireOperation(request.authorization.dispatch.permit.operationUUID, in: header)
        let now = try ClusterEnrolledLinkHandshake.milliseconds()
        let handoff = try await session.verifiedHandoff(nowMilliseconds: now)
        let requireSession = try await session.handoffValidator(for: link, nowMilliseconds: now)
        try requireSession()
        let audit = recorder.map { ClusterExecutionWireAudit(recorder: $0, subject: handoff.nodeID.rawValue, side: .worker) }
        let result = try await ClusterExecutionWireAudit.run(audit, request: auditRequest(request, payload: bytes), beginning: "accepted") {
            try requireSession()
            let result = try await handler(request, handoff, requireSession)
            try result.validate(for: request)
            try requireSession()
            return result
        } outcome: { $0.status.rawValue }
        let reply = Reply(requestUUID: request.requestUUID, clusterOperationUUID: request.authorization.dispatch.permit.operationUUID, result: result)
        let response = try ControlPlaneCanonicalJSON.encode(reply)
        try requireSession()
        try await stream.sendFrame(response, maximumPayloadBytes: replyLimit)
        try await stream.finishSending()
    }
}
