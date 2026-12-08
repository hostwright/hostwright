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
    enum Format: UInt8, CaseIterable, Comparable {
        case legacy = 75
        case streamTrace = 77
        case frameTrace = 78

        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

        func marker(operation: UUID) -> Data {
            guard self != .legacy else { return Data([rawValue]) }
            return withUnsafeBytes(of: operation.uuid) { Data([rawValue]) + Data($0) }
        }
    }

    private static let maximumRequest = 4_096
    private static let maximumReply = ClusterRemoteEventPage.maximumEncodedBytes + 4_096
    typealias Handler = @Sendable (ClusterWorkerEventsQuery, ClusterSessionHandoff, UUID) async throws -> ClusterWorkerEventsReply
    enum TraceUnavailable: Error { case noReply }

    static func format(for marker: Data) -> Format? {
        marker.first.flatMap(Format.init(rawValue:))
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
        _ query: ClusterWorkerEventsQuery, on stream: ClusterQUICStream, operation: UUID, format: Format,
        authorize: () throws -> Void = {}
    ) async throws -> ClusterWorkerEventsReply {
        try query.validate()
        let marker = format.marker(operation: operation)
        let requestHeader = format == .frameTrace ? marker : Data()
        let replyHeader = format == .legacy ? Data() : marker
        let body = try ControlPlaneCanonicalJSON.encode(query)
        let firstReply: Data?
        try authorize()
        do {
            try await stream.sendFrame(marker, maximumPayloadBytes: marker.count)
            try authorize()
            try await stream.sendFrame(requestHeader + body, maximumPayloadBytes: maximumRequest + requestHeader.count)
            try await stream.finishSending()
            firstReply = try await stream.receiveFrame(maximumPayloadBytes: maximumReply + replyHeader.count)
        } catch is NWError where format != .legacy {
            try Task.checkCancellation()
            throw TraceUnavailable.noReply
        } catch ClusterQUICLinkError.closed where format != .legacy {
            try Task.checkCancellation()
            throw TraceUnavailable.noReply
        }
        guard let firstReply else {
            if format != .legacy { throw TraceUnavailable.noReply }
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        let bytes = try tracedBody(firstReply, header: replyHeader)
        guard try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        let envelope = try JSONDecoder().decode(Envelope.self, from: bytes)
        guard try ControlPlaneCanonicalJSON.encode(envelope) == bytes else { throw ClusterEnrolledLinkError.invalidHandshake }
        try envelope.validate(for: query)
        try authorize()
        return envelope.reply
    }

    static func decodeRequest(_ bytes: Data) throws -> ClusterWorkerEventsQuery {
        let query = try ClusterCanonicalWireJSON.decode(ClusterWorkerEventsQuery.self, from: bytes, limit: maximumRequest)
        try query.validate()
        return query
    }

    static func serve(on stream: ClusterQUICStream, marker: Data, session: ClusterLinkWorkerSession, handler: Handler) async throws {
        _ = try await session.verifiedHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        guard let operation = await session.authenticatedChallengeUUID, let format = format(for: marker) else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        guard marker == format.marker(operation: operation) else { throw ClusterEnrolledLinkError.unauthorizedPeer }
        let requestHeader = format == .frameTrace ? marker : Data()
        let replyHeader = format == .legacy ? Data() : marker
        guard let payload = try await stream.receiveFrame(maximumPayloadBytes: maximumRequest + requestHeader.count),
              try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else { throw ClusterEnrolledLinkError.invalidHandshake }
        let bytes = try tracedBody(payload, header: requestHeader)
        let query = try decodeRequest(bytes)
        let handoff = try await session.verifiedHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        let envelope = Envelope(request: query, workerRelease: HostwrightIdentity.version, reply: try await handler(query, handoff, operation))
        try envelope.validate(for: query)
        _ = try await session.verifiedHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        try await stream.sendFrame(replyHeader + ControlPlaneCanonicalJSON.encode(envelope),
                                   maximumPayloadBytes: maximumReply + replyHeader.count)
        try await stream.finishSending()
    }

    private static func tracedBody(_ payload: Data, header: Data) throws -> Data {
        guard payload.starts(with: header) else { throw ClusterEnrolledLinkError.unauthorizedPeer }
        return payload.dropFirst(header.count)
    }
}
