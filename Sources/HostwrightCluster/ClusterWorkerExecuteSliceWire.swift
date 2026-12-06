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
    static let marker = Data([47])
    private static let maximumResponseBytes = 1_024

    private struct Request: Codable {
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

    private struct Reply: Codable {
        let requestUUID: UUID
        let result: ClusterWorkerExecuteSliceResult
    }

    typealias Handler = @Sendable (
        ClusterWorkerPlanSliceRequest, String, ClusterSessionHandoff, @escaping @Sendable () throws -> Void
    ) async throws -> ClusterWorkerExecuteSliceResult

    static func send(
        _ slice: ClusterWorkerPlanSliceRequest, confirmation: String, on stream: ClusterQUICStream,
        beforeSending: () throws -> Void
    ) async throws -> ClusterWorkerExecuteSliceResult {
        let request = Request(slice: slice, confirmation: confirmation)
        try request.validate()
        let encoded = try ControlPlaneCanonicalJSON.encode(request)
        try beforeSending()
        try await stream.sendFrame(marker, maximumPayloadBytes: 1)
        try beforeSending()
        try await stream.sendFrame(encoded, maximumPayloadBytes: ClusterLinkFrame.maximumPayloadBytes)
        try await stream.finishSending()
        guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: maximumResponseBytes),
              try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        let reply = try JSONDecoder().decode(Reply.self, from: bytes)
        guard reply.requestUUID == slice.requestUUID, reply.result.operationUUID == slice.operationUUID,
              reply.result.nodePlanSHA256 == confirmation,
              reply.result.waitingPlacementID == nil || reply.result.status == .interrupted,
              try ControlPlaneCanonicalJSON.encode(reply) == bytes else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        return reply.result
    }

    static func serve(on stream: ClusterQUICStream, link: ClusterQUICLink, session: ClusterLinkWorkerSession, handler: Handler) async throws {
        _ = try await session.verifiedHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: ClusterLinkFrame.maximumPayloadBytes),
              try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        let request = try JSONDecoder().decode(Request.self, from: bytes)
        try request.validate()
        guard try ControlPlaneCanonicalJSON.encode(request) == bytes else { throw ClusterEnrolledLinkError.invalidHandshake }
        try ClusterNodeSessionMode(localRelease: HostwrightIdentity.version, peerRelease: request.slice.controlRelease).require(.assignment)
        let now = try ClusterEnrolledLinkHandshake.milliseconds()
        let handoff = try await session.verifiedHandoff(nowMilliseconds: now)
        let requireLiveSession = try await session.handoffValidator(for: link, nowMilliseconds: now)
        let result = try await handler(request.slice, request.confirmation, handoff, requireLiveSession)
        try requireLiveSession()
        guard result.operationUUID == request.slice.operationUUID, result.nodePlanSHA256 == request.confirmation,
              result.waitingPlacementID == nil || result.status == .interrupted else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        try await stream.sendFrame(
            ControlPlaneCanonicalJSON.encode(Reply(requestUUID: request.slice.requestUUID, result: result)),
            maximumPayloadBytes: maximumResponseBytes
        )
        try await stream.finishSending()
    }
}
