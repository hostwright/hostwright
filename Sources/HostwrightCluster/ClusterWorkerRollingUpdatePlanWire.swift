import Foundation
import HostwrightControlPlane
import HostwrightCore
import HostwrightState

package struct ClusterWorkerRollingUpdatePlanRequest: Codable, Equatable, Sendable {
    package private(set) var requestUUID: UUID
    package let binding: ClusterAssignmentBinding
    package let observation: ClusterDependencyFact
    package let canonicalManifest: String
    package let controlRelease: String

    package init(binding: ClusterAssignmentBinding, observation: ClusterDependencyFact, canonicalManifest: String) throws {
        requestUUID = UUID()
        self.binding = binding
        self.observation = observation
        self.canonicalManifest = canonicalManifest
        controlRelease = HostwrightIdentity.version
        try validate()
    }

    func wireAttempt() -> Self {
        var attempt = self
        attempt.requestUUID = UUID()
        return attempt
    }

    func validate() throws {
        try observation.requireValid()
        let target = observation.target
        guard target.projectUUID == binding.projectUUID, target.assignmentGeneration == binding.generation,
              observation.resourceUUID != nil, observation.restartVerified == nil,
              observation.state == .started || observation.state == .ready,
              (1...ClusterAssignmentRecoveryInputs.maximumManifestBytes).contains(canonicalManifest.utf8.count) else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        try ClusterNodeSessionMode(localRelease: HostwrightIdentity.version, peerRelease: controlRelease).require(.assignment)
    }
}

package struct ClusterWorkerRollingUpdatePlan: Codable, Equatable, Sendable {
    package let planSHA256: String
    package let previousResourceUUID: UUID
    package let replacementResourceUUID: UUID

    package init(planSHA256: String, previousResourceUUID: UUID, replacementResourceUUID: UUID) {
        self.planSHA256 = planSHA256
        self.previousResourceUUID = previousResourceUUID
        self.replacementResourceUUID = replacementResourceUUID
    }

    func validate(for request: ClusterWorkerRollingUpdatePlanRequest) throws {
        guard planSHA256.wholeMatch(of: /[0-9a-f]{64}/) != nil,
              previousResourceUUID == request.observation.resourceUUID, replacementResourceUUID != previousResourceUUID else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
    }
}

package struct ClusterWorkerRollingUpdatePrepareRequest: Codable, Equatable, Sendable {
    package let plan: ClusterWorkerRollingUpdatePlanRequest
    package let authorization: ClusterWorkerRolloutPreparation.Authorization

    package init(plan: ClusterWorkerRollingUpdatePlanRequest, authorization: ClusterWorkerRolloutPreparation.Authorization) throws {
        self.plan = plan
        self.authorization = authorization
        try validate()
    }

    func validate() throws {
        try plan.validate()
        try authorization.validate()
        let dispatch = authorization.dispatch
        let fact = plan.observation
        guard plan.binding == dispatch.permit.assignment, fact == authorization.observation else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
    }
}

enum ClusterWorkerRollingUpdatePlanWire {
    private static let maximumResponseBytes = 512
    typealias Handler = @Sendable (ClusterWorkerRollingUpdatePlanRequest, ClusterSessionHandoff) async throws -> ClusterWorkerRollingUpdatePlan

    typealias PrepareHandler = @Sendable (
        ClusterWorkerRollingUpdatePrepareRequest, ClusterSessionHandoff, @escaping @Sendable () throws -> Void
    ) async throws -> ClusterWorkerRollingUpdatePlan

    struct Reply: Codable {
        let requestUUID: UUID
        let clusterOperationUUID: UUID
        let plan: ClusterWorkerRollingUpdatePlan
    }

    private static func auditRequest(
        _ plan: ClusterWorkerRollingUpdatePlanRequest, payload: Data, command: String, planSHA256: String? = nil
    ) -> ClusterExecutionWireAudit.Request {
        .init(scope: .rollout, operation: plan.observation.clusterOperationUUID, request: plan.requestUUID,
              worker: plan.observation.target.nodeUUID, planSHA256: planSHA256, command: command, payload: payload)
    }

    static func send(
        _ request: ClusterWorkerRollingUpdatePlanRequest, audit: ClusterExecutionWireAudit?,
        authorize: () throws -> Void, open: () async throws -> ClusterOperationSelector.Opened
    ) async throws -> ClusterWorkerRollingUpdatePlan {
        try request.validate()
        let bytes = try ControlPlaneCanonicalJSON.encode(request)
        try authorize()
        let plan = try await ClusterExecutionWireAudit.run(audit, request: auditRequest(request, payload: bytes, command: "plan"),
                                                          beginning: "issued") {
            let opened = try await open()
            let stream = opened.stream
            defer { stream.cancel() }
            try opened.authorize()
            try await stream.sendFrame(bytes, maximumPayloadBytes: ClusterLinkFrame.maximumPayloadBytes)
            try await stream.finishSending()
            let result = try await receive(for: request, on: stream)
            try opened.authorize()
            return result
        } outcome: { _ in "planned" }
        try authorize()
        return plan
    }

    private static func receive(
        for request: ClusterWorkerRollingUpdatePlanRequest, on stream: ClusterQUICStream
    ) async throws -> ClusterWorkerRollingUpdatePlan {
        guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: maximumResponseBytes),
              try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else { throw ClusterEnrolledLinkError.invalidHandshake }
        let reply = try decodeReply(bytes)
        guard reply.requestUUID == request.requestUUID,
              reply.clusterOperationUUID == request.observation.clusterOperationUUID else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        try reply.plan.validate(for: request)
        return reply.plan
    }

    static func prepare(
        _ request: ClusterWorkerRollingUpdatePrepareRequest, audit: ClusterExecutionWireAudit?,
        authorize: () throws -> Void, open: () async throws -> ClusterOperationSelector.Opened
    ) async throws -> ClusterWorkerRollingUpdatePlan {
        try request.validate()
        let bytes = try ControlPlaneCanonicalJSON.encode(request)
        let trace = auditRequest(request.plan, payload: bytes, command: "prepare", planSHA256: request.authorization.planSHA256)
        try authorize()
        let plan = try await ClusterExecutionWireAudit.run(audit, request: trace, beginning: "issued") {
            let opened = try await open()
            let stream = opened.stream
            defer { stream.cancel() }
            try opened.authorize()
            try await stream.sendFrame(bytes, maximumPayloadBytes: ClusterLinkFrame.maximumPayloadBytes)
            try await stream.finishSending()
            let result = try await receive(for: request.plan, on: stream)
            try requireExpectedPlan(result, for: request)
            try opened.authorize()
            return result
        } outcome: { _ in "prepared" }
        try authorize()
        return plan
    }

    static func decodeReply(_ bytes: Data) throws -> Reply {
        try ClusterCanonicalWireJSON.decode(Reply.self, from: bytes, limit: maximumResponseBytes)
    }

    static func decodePreparation(_ bytes: Data) throws -> ClusterWorkerRollingUpdatePrepareRequest {
        let request = try ClusterCanonicalWireJSON.decode(
            ClusterWorkerRollingUpdatePrepareRequest.self, from: bytes, limit: ClusterLinkFrame.maximumPayloadBytes
        )
        try request.validate()
        return request
    }

    static func servePreparation(
        on stream: ClusterQUICStream, header: Data, link: ClusterQUICLink, session: ClusterLinkWorkerSession,
        recorder: (any ControlSecurityAuditRecording)?, handler: PrepareHandler
    ) async throws {
        _ = try await session.verifiedHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        try await ClusterOperationSelector.rolloutPreparation.acknowledge(header, on: stream)
        guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: ClusterLinkFrame.maximumPayloadBytes),
              try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else { throw ClusterEnrolledLinkError.invalidHandshake }
        let request = try decodePreparation(bytes)
        try ClusterOperationSelector.rolloutPreparation.requireOperation(request.plan.observation.clusterOperationUUID, in: header)
        let now = try ClusterEnrolledLinkHandshake.milliseconds()
        let handoff = try await session.verifiedHandoff(nowMilliseconds: now)
        let requireLiveSession = try await session.handoffValidator(for: link, nowMilliseconds: now)
        try requireLiveSession()
        let audit = recorder.map { ClusterExecutionWireAudit(recorder: $0, subject: handoff.nodeID.rawValue, side: .worker) }
        let trace = auditRequest(request.plan, payload: bytes, command: "prepare", planSHA256: request.authorization.planSHA256)
        let result = try await ClusterExecutionWireAudit.run(audit, request: trace, beginning: "accepted") {
            try requireLiveSession()
            let result = try await handler(request, handoff, requireLiveSession)
            try result.validate(for: request.plan)
            try requireExpectedPlan(result, for: request)
            try requireLiveSession()
            return result
        } outcome: { _ in "prepared" }
        try await sendReply(result, for: request.plan, on: stream, requireLive: requireLiveSession)
    }

    private static func requireExpectedPlan(
        _ plan: ClusterWorkerRollingUpdatePlan, for request: ClusterWorkerRollingUpdatePrepareRequest
    ) throws {
        guard plan.planSHA256 == request.authorization.planSHA256,
              plan.replacementResourceUUID == request.authorization.dispatch.replacementResourceUUID else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
    }

    static func decodeRequest(_ bytes: Data) throws -> ClusterWorkerRollingUpdatePlanRequest {
        let request = try ClusterCanonicalWireJSON.decode(
            ClusterWorkerRollingUpdatePlanRequest.self, from: bytes, limit: ClusterLinkFrame.maximumPayloadBytes
        )
        try request.validate()
        return request
    }

    static func serve(
        on stream: ClusterQUICStream, header: Data, link: ClusterQUICLink, session: ClusterLinkWorkerSession,
        recorder: (any ControlSecurityAuditRecording)?, handler: Handler
    ) async throws {
        _ = try await session.verifiedHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        try await ClusterOperationSelector.rolloutPlan.acknowledge(header, on: stream)
        guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: ClusterLinkFrame.maximumPayloadBytes),
              try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else { throw ClusterEnrolledLinkError.invalidHandshake }
        let request = try decodeRequest(bytes)
        try ClusterOperationSelector.rolloutPlan.requireOperation(request.observation.clusterOperationUUID, in: header)
        let now = try ClusterEnrolledLinkHandshake.milliseconds()
        let handoff = try await session.verifiedHandoff(nowMilliseconds: now)
        let requireLive = try await session.handoffValidator(for: link, nowMilliseconds: now)
        try requireLive()
        let audit = recorder.map { ClusterExecutionWireAudit(recorder: $0, subject: handoff.nodeID.rawValue, side: .worker) }
        let plan = try await ClusterExecutionWireAudit.run(audit, request: auditRequest(request, payload: bytes, command: "plan"),
                                                         beginning: "accepted") {
            try requireLive()
            let plan = try await handler(request, handoff)
            try plan.validate(for: request)
            try Task.checkCancellation()
            try requireLive()
            return plan
        } outcome: { _ in "planned" }
        try await sendReply(plan, for: request, on: stream, requireLive: requireLive)
    }

    private static func sendReply(
        _ plan: ClusterWorkerRollingUpdatePlan, for request: ClusterWorkerRollingUpdatePlanRequest, on stream: ClusterQUICStream,
        requireLive: () throws -> Void
    ) async throws {
        let reply = Reply(requestUUID: request.requestUUID, clusterOperationUUID: request.observation.clusterOperationUUID, plan: plan)
        let bytes = try ControlPlaneCanonicalJSON.encode(reply)
        try requireLive()
        try await stream.sendFrame(bytes, maximumPayloadBytes: maximumResponseBytes)
        try await stream.finishSending()
    }
}

extension ClusterEnrolledHeartbeat.ControlSession {
    package func planRollingUpdate(
        _ request: ClusterWorkerRollingUpdatePlanRequest, timeout: Duration,
        recorder: (any ControlSecurityAuditRecording)? = nil, subject: String? = nil,
        authorize: @escaping @Sendable () throws -> Void
    ) async throws -> ClusterWorkerRollingUpdatePlan {
        guard worker.identity.nodeID == ClusterNodeID(uuid: request.observation.target.nodeUUID) else {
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
            return try await ClusterWorkerRollingUpdatePlanWire.send(request.wireAttempt(), audit: audit, authorize: requireCurrent) {
                try await openOperationStream(.rolloutPlan, operation: request.observation.clusterOperationUUID,
                                              priority: .control, authorize: requireCurrent)
            }
        }
    }

    package func prepareRollingUpdate(
        _ request: ClusterWorkerRollingUpdatePrepareRequest, timeout: Duration,
        recorder: (any ControlSecurityAuditRecording)? = nil, subject: String? = nil,
        authorize: @escaping @Sendable () throws -> Void
    ) async throws -> ClusterWorkerRollingUpdatePlan {
        guard worker.identity.nodeID == ClusterNodeID(uuid: request.plan.observation.target.nodeUUID),
              worker.certificateSHA256 == request.authorization.serverSHA256 else {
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
            let attempt = try ClusterWorkerRollingUpdatePrepareRequest(plan: request.plan.wireAttempt(), authorization: request.authorization)
            return try await ClusterWorkerRollingUpdatePlanWire.prepare(attempt, audit: audit, authorize: requireCurrent) {
                try await openOperationStream(.rolloutPreparation, operation: request.plan.observation.clusterOperationUUID,
                                              priority: .control, authorize: requireCurrent)
            }
        }
    }

    package func executeRollingUpdate(
        _ request: ClusterWorkerRollingUpdateExecuteRequest, timeout: Duration,
        recorder: (any ControlSecurityAuditRecording)? = nil, subject: String? = nil,
        authorizeReply: @escaping @Sendable () throws -> Void,
        authorize: @escaping @Sendable () throws -> Void
    ) async throws -> ClusterWorkerRollingUpdateExecuteResult {
        let authorization = request.authorization
        guard worker.identity.nodeID == ClusterNodeID(uuid: authorization.dispatch.permit.target.nodeUUID),
              worker.certificateSHA256 == authorization.serverSHA256 else { throw ClusterEnrolledLinkError.unauthorizedPeer }
        return try await withQUICTimeout(timeout) {
            let requireCurrent: @Sendable () throws -> Void = {
                try requireUnfenced()
                try authorize()
            }
            let audit = recorder.flatMap { recorder in
                subject.map { ClusterExecutionWireAudit(recorder: recorder, subject: $0, side: .control) }
            }
            return try await ClusterWorkerRollingUpdateExecuteWire.send(request.wireAttempt(), audit: audit, authorize: requireCurrent,
                authorizeReply: {
                    try requireUnfenced()
                    try authorizeReply()
                }, open: {
                    try await openOperationStream(.rolloutExecution, operation: authorization.dispatch.permit.operationUUID,
                                                  priority: .control, authorize: requireCurrent)
                })
        }
    }
}
