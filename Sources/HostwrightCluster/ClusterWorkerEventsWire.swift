import Foundation
import HostwrightControlPlane
import HostwrightCore
import HostwrightState

package struct ClusterWorkerEventsQuery: Codable, Equatable, Sendable {
    package let requestUUID: UUID
    package let targetNodeUUID: UUID
    package let after: String?
    let controlRelease: String

    package init(targetNodeUUID: UUID, after: String?) {
        requestUUID = UUID()
        self.targetNodeUUID = targetNodeUUID
        self.after = after
        controlRelease = HostwrightIdentity.version
    }

    fileprivate func validate() throws {
        try ClusterNodeSessionMode(localRelease: HostwrightIdentity.version, peerRelease: controlRelease).require(.events)
        _ = try after.map(HostwrightEventCursor.init(token:))
    }
}

package enum ClusterWorkerEventsReply: Codable, Sendable {
    case page(ClusterRemoteEventPage)
    case cursorIntegrityMismatch
}

enum ClusterWorkerEventsWire {
    static let marker = Data([75])
    private static let maximumRequest = 4_096
    private static let maximumReply = ClusterRemoteEventPage.maximumEncodedBytes + 4_096
    typealias Handler = @Sendable (ClusterWorkerEventsQuery, ClusterSessionHandoff, UUID) async throws -> ClusterWorkerEventsReply

    private struct Envelope: Codable {
        let request: ClusterWorkerEventsQuery
        let workerRelease: String
        let reply: ClusterWorkerEventsReply

        func validate(for query: ClusterWorkerEventsQuery) throws {
            try ClusterNodeSessionMode(localRelease: HostwrightIdentity.version, peerRelease: workerRelease).require(.events)
            guard request == query else { throw ClusterEnrolledLinkError.invalidHandshake }
            if case .page(let page) = reply {
                guard page.nodeUUID == query.targetNodeUUID, page.requestedCursor == query.after,
                      try ControlPlaneCanonicalJSON.encode(page).count <= ClusterRemoteEventPage.maximumEncodedBytes else {
                    throw ClusterRemoteEventError.invalidPage
                }
            }
        }
    }

    static func send(_ query: ClusterWorkerEventsQuery, on stream: ClusterQUICStream) async throws -> ClusterWorkerEventsReply {
        try query.validate()
        try await stream.sendFrame(marker, maximumPayloadBytes: 1)
        try await stream.sendFrame(ControlPlaneCanonicalJSON.encode(query), maximumPayloadBytes: maximumRequest)
        try await stream.finishSending()
        guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: maximumReply),
              try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else { throw ClusterEnrolledLinkError.invalidHandshake }
        let envelope = try JSONDecoder().decode(Envelope.self, from: bytes)
        guard try ControlPlaneCanonicalJSON.encode(envelope) == bytes else { throw ClusterEnrolledLinkError.invalidHandshake }
        try envelope.validate(for: query)
        return envelope.reply
    }

    static func serve(on stream: ClusterQUICStream, session: ClusterLinkWorkerSession, handler: Handler) async throws {
        _ = try await session.verifiedHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: maximumRequest),
              try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else { throw ClusterEnrolledLinkError.invalidHandshake }
        let query = try JSONDecoder().decode(ClusterWorkerEventsQuery.self, from: bytes)
        try query.validate()
        guard try ControlPlaneCanonicalJSON.encode(query) == bytes else { throw ClusterEnrolledLinkError.invalidHandshake }
        let handoff = try await session.verifiedHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        guard let operation = await session.authenticatedChallengeUUID else { throw ClusterEnrolledLinkError.invalidHandshake }
        let envelope = Envelope(request: query, workerRelease: HostwrightIdentity.version, reply: try await handler(query, handoff, operation))
        try envelope.validate(for: query)
        _ = try await session.verifiedHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        try await stream.sendFrame(ControlPlaneCanonicalJSON.encode(envelope), maximumPayloadBytes: maximumReply)
        try await stream.finishSending()
    }
}
