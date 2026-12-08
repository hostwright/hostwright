import Foundation
import HostwrightControlPlane
import HostwrightCore
import HostwrightState

package struct ClusterWorkerSecretStageReceipt: Codable, Equatable, Sendable {
    package let operationUUID: UUID
    package let nodeUUID: UUID
    package let assignmentUUID: UUID
    package let nodePlanSHA256: String
    package let bindings: [ClusterSecretBindingScope]

    package init(
        operationUUID: UUID, nodeUUID: UUID, assignmentUUID: UUID, nodePlanSHA256: String, bindings: [ClusterSecretBindingScope]
    ) {
        self.operationUUID = operationUUID
        self.nodeUUID = nodeUUID
        self.assignmentUUID = assignmentUUID
        self.nodePlanSHA256 = nodePlanSHA256
        self.bindings = bindings
    }

    func requireMatching(_ request: ClusterWorkerSecretStageWire.Request) throws {
        let slice = request.slice
        guard let offer = slice.offer, operationUUID == slice.operationUUID, nodeUUID == slice.targetNodeUUID,
              assignmentUUID == offer.assignmentUUID, nodePlanSHA256 == request.confirmation, !bindings.isEmpty,
              Set(bindings.map(\.bindingUUID)).count == bindings.count,
              bindings.allSatisfy({ $0.assignmentUUID == assignmentUUID && $0.nodeUUID == nodeUUID && $0.projectUUID == offer.projectUUID }) else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
    }
}

enum ClusterWorkerSecretStageWire {
    static let selector = ClusterOperationSelector.secretStage

    struct Request: Codable {
        let slice: ClusterWorkerPlanSliceRequest
        let confirmation: String

        func validate() throws {
            try slice.validate()
            guard slice.command == .up, slice.offer != nil, confirmation.wholeMatch(of: /[0-9a-f]{64}/) != nil else {
                throw ClusterEnrolledLinkError.invalidHandshake
            }
            try ClusterNodeSessionMode(localRelease: HostwrightIdentity.version, peerRelease: slice.controlRelease).require(.secret)
        }
    }

    struct Reply: Codable {
        let requestUUID: UUID
        let receipt: ClusterWorkerSecretStageReceipt
    }

    static func send(
        _ slice: ClusterWorkerPlanSliceRequest, confirmation: String, audit: ClusterExecutionWireAudit?,
        authorize: @Sendable () throws -> Void, open: () async throws -> ClusterOperationSelector.Opened
    ) async throws -> ClusterWorkerSecretStageReceipt {
        let request = Request(slice: slice, confirmation: confirmation)
        try request.validate()
        let encoded = try ControlPlaneCanonicalJSON.encode(request)
        try authorize()
        let receipt = try await ClusterExecutionWireAudit.run(audit, request: try auditRequest(request), beginning: "issued") {
            let opened = try await open()
            let stream = opened.stream
            defer { stream.cancel() }
            try opened.authorize()
            try await stream.sendFrame(encoded, maximumPayloadBytes: ClusterLinkFrame.maximumPayloadBytes)
            try await stream.finishSending()
            guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: ClusterLinkFrame.maximumPayloadBytes),
                  try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else {
                throw ClusterEnrolledLinkError.invalidHandshake
            }
            let reply = try decodeReply(bytes)
            guard reply.requestUUID == slice.requestUUID else { throw ClusterEnrolledLinkError.invalidHandshake }
            try reply.receipt.requireMatching(request)
            try opened.authorize()
            return reply.receipt
        } outcome: { _ in "staged" }
        try authorize()
        return receipt
    }

    private static func auditRequest(_ request: Request) throws -> ClusterExecutionWireAudit.Request {
        let slice = request.slice
        guard let offer = slice.offer else { throw ClusterEnrolledLinkError.invalidHandshake }
        let binding = try offer.confirmed(nodePlanSHA256: request.confirmation)
        return .init(scope: .secret, operation: slice.operationUUID, request: slice.requestUUID,
            worker: slice.targetNodeUUID, planSHA256: request.confirmation, command: "stage",
            payload: try ControlPlaneCanonicalJSON.encode(binding))
    }

    static func decodeRequest(_ bytes: Data) throws -> Request {
        let request = try ClusterCanonicalWireJSON.decode(Request.self, from: bytes, limit: ClusterLinkFrame.maximumPayloadBytes)
        try request.validate()
        return request
    }

    static func decodeReply(_ bytes: Data) throws -> Reply {
        try ClusterCanonicalWireJSON.decode(Reply.self, from: bytes, limit: ClusterLinkFrame.maximumPayloadBytes)
    }

    static func serve(
        on stream: ClusterQUICStream, selectorHeader: Data, link: ClusterQUICLink, session: ClusterLinkWorkerSession,
        recorder: (any ControlSecurityAuditRecording)?, handler: ClusterEnrolledHeartbeat.SecretStageHandler
    ) async throws {
        _ = try await session.verifiedHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        try await selector.acknowledge(selectorHeader, on: stream)
        guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: ClusterLinkFrame.maximumPayloadBytes),
              try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        let request = try decodeRequest(bytes)
        try selector.requireOperation(request.slice.operationUUID, in: selectorHeader)
        let now = try ClusterEnrolledLinkHandshake.milliseconds()
        let handoff = try await session.verifiedHandoff(nowMilliseconds: now)
        let requireLive = try await session.handoffValidator(for: link, nowMilliseconds: now)
        let audit = recorder.map { ClusterExecutionWireAudit(recorder: $0, subject: handoff.nodeID.rawValue, side: .worker) }
        let receipt = try await ClusterExecutionWireAudit.run(audit, request: try auditRequest(request), beginning: "accepted") {
            try requireLive()
            let receipt = try await handler(request.slice, request.confirmation, handoff, requireLive)
            try receipt.requireMatching(request)
            try requireLive()
            return receipt
        } outcome: { _ in "staged" }
        let response = try ControlPlaneCanonicalJSON.encode(Reply(requestUUID: request.slice.requestUUID, receipt: receipt))
        try requireLive()
        try await stream.sendFrame(response, maximumPayloadBytes: ClusterLinkFrame.maximumPayloadBytes)
        try await stream.finishSending()
    }
}
