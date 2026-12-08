import Foundation
import HostwrightControlPlane
import HostwrightState

enum ClusterWorkerReplicaObservationWire {
    static let selector = ClusterOperationSelector.replicaObservation
    private static let maximumBytes = 65_536
    typealias Handler = @Sendable (ClusterWorkerReadinessCollection, ClusterSessionHandoff) async throws -> [ClusterReplicaObservation]

    struct Reply: Codable {
        let requestUUID: UUID
        let clusterOperationUUID: UUID
        let samples: [ClusterReplicaObservation]

        func validate(for request: ClusterWorkerReadinessCollection) throws {
            guard requestUUID == request.requestUUID, clusterOperationUUID == request.operationUUID,
                  samples.map(\.target) == request.targets,
                  samples.allSatisfy(\.isValid) else {
                throw ClusterEnrolledLinkError.invalidHandshake
            }
        }
    }

    private static func auditRequest(_ request: ClusterWorkerReadinessCollection, bytes: Data) -> ClusterExecutionWireAudit.Request {
        .init(scope: .status, operation: request.operationUUID, request: request.requestUUID, worker: request.targetNodeUUID,
              planSHA256: request.binding.nodePlanSHA256, command: "observe", payload: bytes)
    }

    static func send(
        _ request: ClusterWorkerReadinessCollection,
        audit: ClusterExecutionWireAudit?, authorize: @Sendable () throws -> Void,
        open: () async throws -> ClusterOperationSelector.Opened
    ) async throws -> [ClusterReplicaObservation] {
        try request.validate()
        guard request.targets.count <= 4 else { throw ClusterEnrolledLinkError.invalidHandshake }
        let bytes = try ControlPlaneCanonicalJSON.encode(request)
        try authorize()
        let samples = try await ClusterExecutionWireAudit.run(audit, request: auditRequest(request, bytes: bytes), beginning: "issued") {
            let opened = try await open()
            let stream = opened.stream
            defer { stream.cancel() }
            try opened.authorize()
            try await stream.sendFrame(bytes, maximumPayloadBytes: maximumBytes)
            try await stream.finishSending()
            guard let response = try await stream.receiveFrame(maximumPayloadBytes: maximumBytes),
                  try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else { throw ClusterEnrolledLinkError.invalidHandshake }
            let reply = try decodeReply(response)
            try reply.validate(for: request)
            try opened.authorize()
            return reply.samples
        } outcome: { _ in "observed" }
        try authorize()
        return samples
    }

    static func decodeRequest(_ bytes: Data) throws -> ClusterWorkerReadinessCollection {
        let request = try ClusterCanonicalWireJSON.decode(ClusterWorkerReadinessCollection.self, from: bytes, limit: maximumBytes)
        try request.validate()
        guard request.targets.count <= 4 else { throw ClusterEnrolledLinkError.invalidHandshake }
        return request
    }

    static func decodeReply(_ bytes: Data) throws -> Reply {
        try ClusterCanonicalWireJSON.decode(Reply.self, from: bytes, limit: maximumBytes)
    }

    static func serve(
        on stream: ClusterQUICStream, header: Data, link: ClusterQUICLink, session: ClusterLinkWorkerSession,
        recorder: (any ControlSecurityAuditRecording)?, handler: Handler
    ) async throws {
        _ = try await session.verifiedHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        try await selector.acknowledge(header, on: stream)
        guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: maximumBytes),
              try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else { throw ClusterEnrolledLinkError.invalidHandshake }
        let request = try decodeRequest(bytes)
        try selector.requireOperation(request.operationUUID, in: header)
        let now = try ClusterEnrolledLinkHandshake.milliseconds()
        let handoff = try await session.verifiedHandoff(nowMilliseconds: now)
        let requireLiveSession = try await session.handoffValidator(for: link, nowMilliseconds: now)
        try requireLiveSession()
        let audit = recorder.map { ClusterExecutionWireAudit(recorder: $0, subject: handoff.nodeID.rawValue, side: .worker) }
        let reply = try await ClusterExecutionWireAudit.run(audit, request: auditRequest(request, bytes: bytes), beginning: "accepted") {
            let prepared = Reply(requestUUID: request.requestUUID, clusterOperationUUID: request.operationUUID,
                                 samples: try await handler(request, handoff))
            try prepared.validate(for: request)
            try requireLiveSession()
            return prepared
        } outcome: { _ in "observed" }
        let response = try ControlPlaneCanonicalJSON.encode(reply)
        try requireLiveSession()
        try await stream.sendFrame(response, maximumPayloadBytes: maximumBytes)
        try await stream.finishSending()
    }
}
