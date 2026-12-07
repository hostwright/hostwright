import Foundation
import HostwrightControlPlane
import HostwrightCore
import HostwrightState

package struct ClusterWorkerRollingUpdatePlanRequest: Codable, Equatable, Sendable {
    package let requestUUID: UUID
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
    static let marker = Data([65])
    static let prepareMarker = Data([66])
    private static let maximumResponseBytes = 512
    typealias Handler = @Sendable (ClusterWorkerRollingUpdatePlanRequest, ClusterSessionHandoff) async throws -> ClusterWorkerRollingUpdatePlan

    typealias PrepareHandler = @Sendable (
        ClusterWorkerRollingUpdatePrepareRequest, ClusterSessionHandoff, @escaping @Sendable () throws -> Void
    ) async throws -> ClusterWorkerRollingUpdatePlan

    private struct Reply: Codable {
        let requestUUID: UUID
        let clusterOperationUUID: UUID
        let plan: ClusterWorkerRollingUpdatePlan
    }

    static func send(
        _ request: ClusterWorkerRollingUpdatePlanRequest, on stream: ClusterQUICStream, authorize: () throws -> Void
    ) async throws -> ClusterWorkerRollingUpdatePlan {
        try request.validate()
        try await stream.sendFrame(marker, maximumPayloadBytes: 1)
        try authorize()
        try await stream.sendFrame(ControlPlaneCanonicalJSON.encode(request), maximumPayloadBytes: ClusterLinkFrame.maximumPayloadBytes)
        try await stream.finishSending()
        return try await receive(for: request, on: stream)
    }

    private static func receive(
        for request: ClusterWorkerRollingUpdatePlanRequest, on stream: ClusterQUICStream
    ) async throws -> ClusterWorkerRollingUpdatePlan {
        guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: maximumResponseBytes),
              try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else { throw ClusterEnrolledLinkError.invalidHandshake }
        let reply = try JSONDecoder().decode(Reply.self, from: bytes)
        guard reply.requestUUID == request.requestUUID,
              reply.clusterOperationUUID == request.observation.clusterOperationUUID,
              try ControlPlaneCanonicalJSON.encode(reply) == bytes else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        try reply.plan.validate(for: request)
        return reply.plan
    }

    static func prepare(
        _ request: ClusterWorkerRollingUpdatePrepareRequest, on stream: ClusterQUICStream, authorize: () throws -> Void
    ) async throws -> ClusterWorkerRollingUpdatePlan {
        try request.validate()
        let bytes = try ControlPlaneCanonicalJSON.encode(request)
        try authorize()
        try await stream.sendFrame(prepareMarker, maximumPayloadBytes: 1)
        try authorize()
        try await stream.sendFrame(bytes, maximumPayloadBytes: ClusterLinkFrame.maximumPayloadBytes)
        try await stream.finishSending()
        let result = try await receive(for: request.plan, on: stream)
        try requireExpectedPlan(result, for: request)
        try authorize()
        return result
    }

    static func servePreparation(
        on stream: ClusterQUICStream, link: ClusterQUICLink, session: ClusterLinkWorkerSession, handler: PrepareHandler
    ) async throws {
        _ = try await session.verifiedHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: ClusterLinkFrame.maximumPayloadBytes),
              try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else { throw ClusterEnrolledLinkError.invalidHandshake }
        let request = try JSONDecoder().decode(ClusterWorkerRollingUpdatePrepareRequest.self, from: bytes)
        try request.validate()
        guard try ControlPlaneCanonicalJSON.encode(request) == bytes else { throw ClusterEnrolledLinkError.invalidHandshake }
        let now = try ClusterEnrolledLinkHandshake.milliseconds()
        let handoff = try await session.verifiedHandoff(nowMilliseconds: now)
        let requireLiveSession = try await session.handoffValidator(for: link, nowMilliseconds: now)
        try requireLiveSession()
        let result = try await handler(request, handoff, requireLiveSession)
        try requireExpectedPlan(result, for: request)
        try requireLiveSession()
        try await sendReply(result, for: request.plan, on: stream)
    }

    private static func requireExpectedPlan(
        _ plan: ClusterWorkerRollingUpdatePlan, for request: ClusterWorkerRollingUpdatePrepareRequest
    ) throws {
        guard plan.planSHA256 == request.authorization.planSHA256,
              plan.replacementResourceUUID == request.authorization.dispatch.replacementResourceUUID else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
    }

    static func serve(on stream: ClusterQUICStream, session: ClusterLinkWorkerSession, handler: Handler) async throws {
        _ = try await session.verifiedHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: ClusterLinkFrame.maximumPayloadBytes),
              try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else { throw ClusterEnrolledLinkError.invalidHandshake }
        let request = try JSONDecoder().decode(ClusterWorkerRollingUpdatePlanRequest.self, from: bytes)
        try request.validate()
        guard try ControlPlaneCanonicalJSON.encode(request) == bytes else { throw ClusterEnrolledLinkError.invalidHandshake }
        let handoff = try await session.verifiedHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        let plan = try await handler(request, handoff)
        try Task.checkCancellation()
        _ = try await session.verifiedHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        try await sendReply(plan, for: request, on: stream)
    }

    private static func sendReply(
        _ plan: ClusterWorkerRollingUpdatePlan, for request: ClusterWorkerRollingUpdatePlanRequest, on stream: ClusterQUICStream
    ) async throws {
        try plan.validate(for: request)
        let reply = Reply(requestUUID: request.requestUUID, clusterOperationUUID: request.observation.clusterOperationUUID, plan: plan)
        try await stream.sendFrame(ControlPlaneCanonicalJSON.encode(reply), maximumPayloadBytes: maximumResponseBytes)
        try await stream.finishSending()
    }
}
