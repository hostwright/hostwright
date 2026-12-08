import Foundation
import HostwrightControlPlane
import HostwrightCore
import HostwrightState

package struct ClusterGatewayReadinessUpdate: Codable, Sendable {
    package let requestUUID: UUID
    package let targetNodeUUID: UUID
    package let operationUUID: UUID
    package let binding: ClusterAssignmentBinding
    package let sequence: UInt64
    package let validForMilliseconds: Int64
    package let placements: [UUID]
    package let controlRelease: String

    package init(
        targetNodeUUID: UUID, operationUUID: UUID, binding: ClusterAssignmentBinding,
        sequence: UInt64, validForMilliseconds: Int64, placements: Set<UUID>
    ) {
        requestUUID = UUID()
        self.targetNodeUUID = targetNodeUUID
        self.operationUUID = operationUUID
        self.binding = binding
        self.sequence = sequence
        self.validForMilliseconds = validForMilliseconds
        self.placements = placements.sorted { $0.uuidString < $1.uuidString }
        controlRelease = HostwrightIdentity.version
    }

    func validate() throws {
        guard sequence > 0, (1...ClusterDependencyFactRepository.maximumReadyAgeMilliseconds).contains(validForMilliseconds),
              placements.count <= 512,
              zip(placements, placements.dropFirst()).allSatisfy({ $0.uuidString < $1.uuidString }) else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        try ClusterNodeSessionMode(localRelease: HostwrightIdentity.version, peerRelease: controlRelease).require(.serviceStream)
    }
}

enum ClusterGatewayReadinessWire {
    static let marker = Data([55])
    private static let maximumBytes = 24_576
    private static let maximumReceiptBytes = 128

    struct Receipt: Codable, Equatable {
        let requestUUID: UUID
        let clusterOperationUUID: UUID

        init(_ update: ClusterGatewayReadinessUpdate) {
            requestUUID = update.requestUUID
            clusterOperationUUID = update.operationUUID
        }
    }

    private static func auditRequest(_ update: ClusterGatewayReadinessUpdate, payload: Data) -> ClusterExecutionWireAudit.Request {
        .init(scope: .readiness, operation: update.operationUUID, request: update.requestUUID, worker: update.targetNodeUUID,
              planSHA256: update.binding.nodePlanSHA256, command: "gateway-update", payload: payload)
    }

    static func send(
        _ update: ClusterGatewayReadinessUpdate, on stream: ClusterQUICStream, audit: ClusterExecutionWireAudit?,
        authorize: @Sendable () throws -> Void
    ) async throws {
        try update.validate()
        let payload = try ControlPlaneCanonicalJSON.encode(update)
        try authorize()
        try await ClusterExecutionWireAudit.run(audit, request: auditRequest(update, payload: payload), beginning: "issued") {
            try await stream.sendFrame(marker, maximumPayloadBytes: 1)
            try authorize()
            try await stream.sendFrame(payload, maximumPayloadBytes: maximumBytes)
            try await stream.finishSending()
            guard let receipt = try await stream.receiveFrame(maximumPayloadBytes: maximumReceiptBytes),
                  try decodeReceipt(receipt) == Receipt(update),
                  try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else {
                throw ClusterEnrolledLinkError.invalidHandshake
            }
            try authorize()
        } outcome: { _ in "acknowledged" }
        try authorize()
    }

    static func decodeUpdate(_ bytes: Data) throws -> ClusterGatewayReadinessUpdate {
        let update = try ClusterCanonicalWireJSON.decode(ClusterGatewayReadinessUpdate.self, from: bytes, limit: maximumBytes)
        try update.validate()
        return update
    }

    static func decodeReceipt(_ bytes: Data) throws -> Receipt {
        try ClusterCanonicalWireJSON.decode(Receipt.self, from: bytes, limit: maximumReceiptBytes)
    }

    static func serve(
        on stream: ClusterQUICStream, link: ClusterQUICLink, session: ClusterLinkWorkerSession,
        recorder: (any ControlSecurityAuditRecording)?, handler: ClusterEnrolledHeartbeat.GatewayReadinessHandler
    ) async throws {
        guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: maximumBytes),
              try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        let update = try decodeUpdate(bytes)
        let now = try ClusterEnrolledLinkHandshake.milliseconds()
        let handoff = try await session.verifiedHandoff(nowMilliseconds: now)
        let requireLive = try await session.handoffValidator(for: link, nowMilliseconds: now)
        try requireLive()
        let audit = recorder.map { ClusterExecutionWireAudit(recorder: $0, subject: handoff.nodeID.rawValue, side: .worker) }
        try await ClusterExecutionWireAudit.run(audit, request: auditRequest(update, payload: bytes), beginning: "accepted") {
            try await handler(update, link, handoff, requireLive)
            try requireLive()
        } outcome: { _ in "applied" }
        try requireLive()
        try await stream.sendFrame(ControlPlaneCanonicalJSON.encode(Receipt(update)), maximumPayloadBytes: maximumReceiptBytes)
        try await stream.finishSending()
    }
}

extension ClusterEnrolledHeartbeat {
    package typealias GatewayReadinessHandler = @Sendable (
        ClusterGatewayReadinessUpdate, ClusterQUICLink, ClusterSessionHandoff, @escaping @Sendable () throws -> Void
    ) async throws -> Void
}

extension ClusterEnrolledHeartbeat.ControlSession {
    package func publishGatewayReadiness(
        _ update: ClusterGatewayReadinessUpdate, timeout: Duration,
        recorder: (any ControlSecurityAuditRecording)? = nil, subject: String? = nil,
        authorize: @escaping @Sendable () throws -> Void
    ) async throws {
        guard worker.identity.nodeID == ClusterNodeID(uuid: update.targetNodeUUID) else {
            throw ClusterEnrolledLinkError.unauthorizedPeer
        }
        try await withQUICTimeout(timeout) {
            let stream = try await openStream()
            defer { stream.cancel() }
            let audit = recorder.flatMap { recorder in
                subject.map { ClusterExecutionWireAudit(recorder: recorder, subject: $0, side: .control) }
            }
            try await ClusterGatewayReadinessWire.send(update, on: stream, audit: audit) {
                try requireUnfenced()
                try authorize()
            }
        }
    }
}
