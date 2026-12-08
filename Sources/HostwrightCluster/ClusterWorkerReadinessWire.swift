import Foundation
import HostwrightControlPlane
import HostwrightCore
import HostwrightState

package struct ClusterWorkerReadinessDelivery: Codable, Sendable {
    package let requestUUID: UUID
    package let targetNodeUUID: UUID
    package let operationUUID: UUID
    package let binding: ClusterAssignmentBinding
    package let controlRelease: String
    package let facts: [ClusterDependencyFact]

    package init(
        targetNodeUUID: UUID, operationUUID: UUID, binding: ClusterAssignmentBinding,
        facts: [ClusterDependencyFact], controlRelease: String = HostwrightIdentity.version
    ) {
        requestUUID = UUID()
        self.targetNodeUUID = targetNodeUUID
        self.operationUUID = operationUUID
        self.binding = binding
        self.controlRelease = controlRelease
        self.facts = facts
    }

    fileprivate func validate() throws {
        guard (1...256).contains(facts.count), Set(facts.map(\.target.placementID)).count == facts.count,
              facts.allSatisfy({ $0.clusterOperationUUID == operationUUID &&
                  $0.target.projectUUID == binding.projectUUID && $0.target.nodeUUID != targetNodeUUID }) else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        try ClusterNodeSessionMode(localRelease: HostwrightIdentity.version, peerRelease: controlRelease).require(.assignment)
        for fact in facts { try fact.requireValid() }
    }
}

enum ClusterWorkerReadinessWire {
    static let marker = Data([48])
    private static let maximumRequestBytes = 262_144
    private static let maximumReplyBytes = 128

    typealias Handler = @Sendable (ClusterWorkerReadinessDelivery, ClusterSessionHandoff) async throws -> Void

    struct Acknowledgment: Encodable {
        let requestUUID: UUID
        let clusterOperationUUID: UUID

        init(_ request: ClusterWorkerReadinessDelivery) {
            requestUUID = request.requestUUID
            clusterOperationUUID = request.operationUUID
        }
    }

    private static func auditRequest(
        _ request: ClusterWorkerReadinessDelivery, payload: Data
    ) -> ClusterExecutionWireAudit.Request {
        .init(scope: .readiness, operation: request.operationUUID, request: request.requestUUID, worker: request.targetNodeUUID,
              planSHA256: request.binding.nodePlanSHA256, command: "deliver", payload: payload)
    }

    static func send(
        _ request: ClusterWorkerReadinessDelivery, on stream: ClusterQUICStream, audit: ClusterExecutionWireAudit?,
        requireLive: () throws -> Void
    ) async throws {
        try request.validate()
        let bytes = try ControlPlaneCanonicalJSON.encode(request)
        try requireLive()
        try await ClusterExecutionWireAudit.run(audit, request: auditRequest(request, payload: bytes), beginning: "issued") {
            try await stream.sendFrame(marker, maximumPayloadBytes: 1)
            try requireLive()
            try await stream.sendFrame(bytes, maximumPayloadBytes: maximumRequestBytes)
            try await stream.finishSending()
            let acknowledgment = try ControlPlaneCanonicalJSON.encode(Acknowledgment(request))
            guard try await stream.receiveFrame(maximumPayloadBytes: maximumReplyBytes) == acknowledgment,
                  try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else {
                throw ClusterEnrolledLinkError.invalidHandshake
            }
            try requireLive()
        } outcome: { _ in "delivered" }
        try requireLive()
    }

    static func serve(
        on stream: ClusterQUICStream, link: ClusterQUICLink, session: ClusterLinkWorkerSession,
        recorder: (any ControlSecurityAuditRecording)?, handler: Handler
    ) async throws {
        _ = try await session.verifiedHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: maximumRequestBytes),
              try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        let request = try decodeRequest(bytes)
        let now = try ClusterEnrolledLinkHandshake.milliseconds()
        let handoff = try await session.verifiedHandoff(nowMilliseconds: now)
        let requireLive = try await session.handoffValidator(for: link, nowMilliseconds: now)
        try requireLive()
        let audit = recorder.map { ClusterExecutionWireAudit(recorder: $0, subject: handoff.nodeID.rawValue, side: .worker) }
        try await ClusterExecutionWireAudit.run(audit, request: auditRequest(request, payload: bytes), beginning: "accepted") {
            try await handler(request, handoff)
            try requireLive()
        } outcome: { _ in "delivered" }
        let response = try ControlPlaneCanonicalJSON.encode(Acknowledgment(request))
        try requireLive()
        try await stream.sendFrame(response, maximumPayloadBytes: maximumReplyBytes)
        try await stream.finishSending()
    }

    static func decodeRequest(_ bytes: Data) throws -> ClusterWorkerReadinessDelivery {
        let request = try ClusterCanonicalWireJSON.decode(ClusterWorkerReadinessDelivery.self, from: bytes, limit: maximumRequestBytes)
        try request.validate()
        return request
    }
}
