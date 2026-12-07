import Foundation
import HostwrightControlPlane
import HostwrightCore
import HostwrightState
import Network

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
    static let tracedMarker: UInt8 = 77
    private static let maximumRequest = 4_096
    private static let maximumReply = ClusterRemoteEventPage.maximumEncodedBytes + 4_096
    typealias Handler = @Sendable (ClusterWorkerEventsQuery, ClusterSessionHandoff, UUID) async throws -> ClusterWorkerEventsReply
    enum TraceUnavailable: Error { case noReply }

    static func traceHeader(_ operation: UUID) -> Data {
        withUnsafeBytes(of: operation.uuid) { Data([tracedMarker]) + Data($0) }
    }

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

    static func send(
        _ query: ClusterWorkerEventsQuery, on stream: ClusterQUICStream, operation: UUID? = nil
    ) async throws -> ClusterWorkerEventsReply {
        try query.validate()
        let header = operation.map(traceHeader)
        let body = try ControlPlaneCanonicalJSON.encode(query)
        let firstReply: Data?
        do {
            let marker = header ?? Self.marker
            try await stream.sendFrame(marker, maximumPayloadBytes: marker.count)
            try await stream.sendFrame(body, maximumPayloadBytes: maximumRequest)
            try await stream.finishSending()
            firstReply = try await stream.receiveFrame(maximumPayloadBytes: maximumReply + (header?.count ?? 0))
        } catch is NWError where header != nil {
            try Task.checkCancellation()
            throw TraceUnavailable.noReply
        } catch ClusterQUICLinkError.closed where header != nil {
            try Task.checkCancellation()
            throw TraceUnavailable.noReply
        }
        guard let firstReply else {
            if header != nil { throw TraceUnavailable.noReply }
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        let bytes: Data
        if let header {
            guard firstReply.starts(with: header) else { throw ClusterEnrolledLinkError.unauthorizedPeer }
            bytes = firstReply.dropFirst(header.count)
        } else {
            bytes = firstReply
        }
        guard try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        let envelope = try JSONDecoder().decode(Envelope.self, from: bytes)
        guard try ControlPlaneCanonicalJSON.encode(envelope) == bytes else { throw ClusterEnrolledLinkError.invalidHandshake }
        try envelope.validate(for: query)
        return envelope.reply
    }

    static func serve(on stream: ClusterQUICStream, marker: Data, session: ClusterLinkWorkerSession, handler: Handler) async throws {
        _ = try await session.verifiedHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        guard let operation = await session.authenticatedChallengeUUID else { throw ClusterEnrolledLinkError.invalidHandshake }
        let header = marker == Self.marker ? Data() : traceHeader(operation)
        guard header.isEmpty || marker == header else { throw ClusterEnrolledLinkError.unauthorizedPeer }
        guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: maximumRequest),
              try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else { throw ClusterEnrolledLinkError.invalidHandshake }
        let query = try JSONDecoder().decode(ClusterWorkerEventsQuery.self, from: bytes)
        try query.validate()
        guard try ControlPlaneCanonicalJSON.encode(query) == bytes else { throw ClusterEnrolledLinkError.invalidHandshake }
        let handoff = try await session.verifiedHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        let envelope = Envelope(request: query, workerRelease: HostwrightIdentity.version, reply: try await handler(query, handoff, operation))
        try envelope.validate(for: query)
        _ = try await session.verifiedHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        try await stream.sendFrame(header + ControlPlaneCanonicalJSON.encode(envelope), maximumPayloadBytes: maximumReply + header.count)
        try await stream.finishSending()
    }
}
