import Foundation
import HostwrightControlPlane
import HostwrightCore
import HostwrightState

package struct ClusterWorkerReadinessCollection: Codable, Sendable {
    package let requestUUID: UUID
    package let targetNodeUUID: UUID
    package let operationUUID: UUID
    package let binding: ClusterAssignmentBinding
    package let targets: [ClusterDependencyTarget]
    package let controlRelease: String

    package init(
        targetNodeUUID: UUID, operationUUID: UUID, binding: ClusterAssignmentBinding,
        targets: [ClusterDependencyTarget], controlRelease: String = HostwrightIdentity.version, requestUUID: UUID = UUID()
    ) {
        self.requestUUID = requestUUID
        self.targetNodeUUID = targetNodeUUID
        self.operationUUID = operationUUID
        self.binding = binding
        self.targets = targets
        self.controlRelease = controlRelease
    }

    func validate() throws {
        guard (1...256).contains(targets.count), Set(targets.map(\.placementID)).count == targets.count,
              targets.allSatisfy({
                  $0.projectUUID == binding.projectUUID && $0.nodeUUID == targetNodeUUID &&
                      $0.assignmentGeneration == binding.generation
              }) else { throw ClusterEnrolledLinkError.invalidHandshake }
        try ClusterNodeSessionMode(localRelease: HostwrightIdentity.version, peerRelease: controlRelease).require(.assignment)
    }
}

enum ClusterWorkerReadinessCollectionWire {
    static let selector = ClusterOperationSelector.readinessCollection
    private static let maximumBytes = 262_144
    typealias Handler = @Sendable (ClusterWorkerReadinessCollection, ClusterSessionHandoff) async throws -> [ClusterDependencyFact]

    struct Reply: Codable {
        let requestUUID: UUID
        let clusterOperationUUID: UUID
        let facts: [ClusterDependencyFact]

        func validate(for request: ClusterWorkerReadinessCollection) throws {
            guard requestUUID == request.requestUUID, clusterOperationUUID == request.operationUUID,
                  facts.map(\.target) == request.targets,
                  facts.allSatisfy({ $0.clusterOperationUUID == request.operationUUID }) else {
                throw ClusterEnrolledLinkError.invalidHandshake
            }
            for fact in facts { try fact.requireValid() }
        }
    }

    private static func auditRequest(
        _ request: ClusterWorkerReadinessCollection, payload: Data
    ) -> ClusterExecutionWireAudit.Request {
        .init(scope: .readiness, operation: request.operationUUID, request: request.requestUUID, worker: request.targetNodeUUID,
              planSHA256: request.binding.nodePlanSHA256, command: "collect", payload: payload)
    }

    static func send(
        _ request: ClusterWorkerReadinessCollection, audit: ClusterExecutionWireAudit?,
        requireLive: () throws -> Void, open: () async throws -> ClusterOperationSelector.Opened
    ) async throws -> [ClusterDependencyFact] {
        try request.validate()
        let bytes = try ControlPlaneCanonicalJSON.encode(request)
        try requireLive()
        let facts = try await ClusterExecutionWireAudit.run(audit, request: auditRequest(request, payload: bytes), beginning: "issued") {
            let opened = try await open()
            let stream = opened.stream
            defer { stream.cancel() }
            try opened.authorize()
            try await stream.sendFrame(bytes, maximumPayloadBytes: maximumBytes)
            try await stream.finishSending()
            guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: maximumBytes),
                  try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else {
                throw ClusterEnrolledLinkError.invalidHandshake
            }
            let reply = try decodeReply(bytes)
            try reply.validate(for: request)
            try opened.authorize()
            return reply.facts
        } outcome: { _ in "collected" }
        try requireLive()
        return facts
    }

    static func decodeReply(_ bytes: Data) throws -> Reply {
        try ClusterCanonicalWireJSON.decode(Reply.self, from: bytes, limit: maximumBytes)
    }

    static func decodeRequest(_ bytes: Data) throws -> ClusterWorkerReadinessCollection {
        let request = try ClusterCanonicalWireJSON.decode(ClusterWorkerReadinessCollection.self, from: bytes, limit: maximumBytes)
        try request.validate()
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
        try selector.requireOperation(request.operationUUID, in: header)
        let now = try ClusterEnrolledLinkHandshake.milliseconds()
        let handoff = try await session.verifiedHandoff(nowMilliseconds: now)
        let requireLive = try await session.handoffValidator(for: link, nowMilliseconds: now)
        try requireLive()
        let audit = recorder.map { ClusterExecutionWireAudit(recorder: $0, subject: handoff.nodeID.rawValue, side: .worker) }
        let reply = try await ClusterExecutionWireAudit.run(audit, request: auditRequest(request, payload: bytes), beginning: "accepted") {
            let reply = Reply(requestUUID: request.requestUUID, clusterOperationUUID: request.operationUUID,
                              facts: try await handler(request, handoff))
            try reply.validate(for: request)
            try requireLive()
            return reply
        } outcome: { _ in "collected" }
        let response = try ControlPlaneCanonicalJSON.encode(reply)
        try requireLive()
        try await stream.sendFrame(response, maximumPayloadBytes: maximumBytes)
        try await stream.finishSending()
    }
}
