import Foundation
import HostwrightControlPlane
import HostwrightCore
import HostwrightState

package struct ClusterWorkerGenerationRequest: Codable, Sendable {
    package let requestUUID: UUID
    package let targetNodeUUID: UUID
    package let projectUUID: UUID
    package let clusterOperationUUID: UUID
    package let controlRelease: String

    package init(targetNodeUUID: UUID, projectUUID: UUID, clusterOperationUUID: UUID, controlRelease: String = HostwrightIdentity.version) {
        requestUUID = UUID()
        self.targetNodeUUID = targetNodeUUID
        self.projectUUID = projectUUID
        self.clusterOperationUUID = clusterOperationUUID
        self.controlRelease = controlRelease
    }

    fileprivate func requireCompatibleRelease() throws {
        try ClusterNodeSessionMode(localRelease: HostwrightIdentity.version, peerRelease: controlRelease).require(.assignment)
    }
}

enum ClusterWorkerGenerationWire {
    static let marker = Data([73])
    private static let maximumBytes = 2_048
    typealias Handler = @Sendable (ClusterWorkerGenerationRequest, ClusterSessionHandoff) async throws -> ClusterWorkerAcceptedGeneration?

    struct Reply: Codable {
        let requestUUID: UUID
        let clusterOperationUUID: UUID
        let report: ClusterWorkerAcceptedGeneration?

        func validate(for request: ClusterWorkerGenerationRequest) throws {
            guard requestUUID == request.requestUUID, clusterOperationUUID == request.clusterOperationUUID,
                  report?.projectUUID == request.projectUUID || report == nil else {
                throw ClusterEnrolledLinkError.invalidHandshake
            }
        }
    }

    static func send(_ request: ClusterWorkerGenerationRequest, on stream: ClusterQUICStream) async throws -> ClusterWorkerAcceptedGeneration? {
        try request.requireCompatibleRelease()
        try await stream.sendFrame(marker, maximumPayloadBytes: 1)
        try await stream.sendFrame(ControlPlaneCanonicalJSON.encode(request), maximumPayloadBytes: maximumBytes)
        try await stream.finishSending()
        guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: maximumBytes),
              try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        let reply = try JSONDecoder().decode(Reply.self, from: bytes)
        guard try ControlPlaneCanonicalJSON.encode(reply) == bytes else { throw ClusterEnrolledLinkError.invalidHandshake }
        try reply.validate(for: request)
        return reply.report
    }

    static func serve(on stream: ClusterQUICStream, session: ClusterLinkWorkerSession, handler: Handler) async throws {
        _ = try await session.verifiedHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: maximumBytes),
              try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        let request = try JSONDecoder().decode(ClusterWorkerGenerationRequest.self, from: bytes)
        try request.requireCompatibleRelease()
        guard try ControlPlaneCanonicalJSON.encode(request) == bytes else { throw ClusterEnrolledLinkError.invalidHandshake }
        let handoff = try await session.verifiedHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        let reply = Reply(requestUUID: request.requestUUID, clusterOperationUUID: request.clusterOperationUUID,
                          report: try await handler(request, handoff))
        try reply.validate(for: request)
        _ = try await session.verifiedHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        try await stream.sendFrame(ControlPlaneCanonicalJSON.encode(reply), maximumPayloadBytes: maximumBytes)
        try await stream.finishSending()
    }
}
