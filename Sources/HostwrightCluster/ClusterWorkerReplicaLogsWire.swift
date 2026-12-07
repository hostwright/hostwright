import Foundation
import HostwrightControlPlane
import HostwrightState

package struct ClusterWorkerReplicaLogsQuery: Codable, Sendable {
    package let target: ClusterWorkerReadinessCollection
    package let lineLimit: Int

    package init(target: ClusterWorkerReadinessCollection, lineLimit: Int) {
        self.target = target
        self.lineLimit = lineLimit
    }

    fileprivate func validate() throws {
        try target.validate()
        guard target.targets.count == 1, (1...ClusterReplicaLogTail.maximumLines).contains(lineLimit) else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
    }
}

enum ClusterWorkerReplicaLogsWire {
    static let marker = Data([76])
    private static let maximumRequest = 4_096
    private static let maximumReply = ClusterReplicaLogTail.maximumTextBytes * 6 + maximumRequest

    struct Envelope: Codable {
        let requestUUID: UUID
        let clusterOperationUUID: UUID
        let read: ClusterReplicaLogRead

        func validate(for query: ClusterWorkerReplicaLogsQuery) throws {
            guard requestUUID == query.target.requestUUID, clusterOperationUUID == query.target.operationUUID else {
                throw ClusterEnrolledLinkError.invalidHandshake
            }
            if case .tail(let tail) = read { try tail.requireValid(requestedLines: query.lineLimit) }
        }
    }

    static func send(
        _ query: ClusterWorkerReplicaLogsQuery, on stream: ClusterQUICStream, authorize: () throws -> Void
    ) async throws -> ClusterReplicaLogRead {
        try query.validate()
        let request = try ControlPlaneCanonicalJSON.encode(query)
        try authorize()
        try await stream.sendFrame(marker, maximumPayloadBytes: 1)
        try authorize()
        try await stream.sendFrame(request, maximumPayloadBytes: maximumRequest)
        try await stream.finishSending()
        guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: maximumReply),
              try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else { throw ClusterEnrolledLinkError.invalidHandshake }
        let envelope = try JSONDecoder().decode(Envelope.self, from: bytes)
        guard try ControlPlaneCanonicalJSON.encode(envelope) == bytes else { throw ClusterEnrolledLinkError.invalidHandshake }
        try envelope.validate(for: query)
        try authorize()
        return envelope.read
    }

    static func serve(
        on stream: ClusterQUICStream, link: ClusterQUICLink, session: ClusterLinkWorkerSession, handler: ClusterEnrolledHeartbeat.ReplicaLogsHandler
    ) async throws {
        _ = try await session.verifiedHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: maximumRequest),
              try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else { throw ClusterEnrolledLinkError.invalidHandshake }
        let query = try JSONDecoder().decode(ClusterWorkerReplicaLogsQuery.self, from: bytes)
        try query.validate()
        guard try ControlPlaneCanonicalJSON.encode(query) == bytes else { throw ClusterEnrolledLinkError.invalidHandshake }
        let now = try ClusterEnrolledLinkHandshake.milliseconds()
        let handoff = try await session.verifiedHandoff(nowMilliseconds: now)
        let requireLive = try await session.handoffValidator(for: link, nowMilliseconds: now)
        try requireLive()
        let envelope = Envelope(requestUUID: query.target.requestUUID, clusterOperationUUID: query.target.operationUUID,
                                read: try await handler(query, handoff, requireLive))
        try envelope.validate(for: query)
        let reply = try ControlPlaneCanonicalJSON.encode(envelope)
        try requireLive()
        try await stream.sendFrame(reply, maximumPayloadBytes: maximumReply)
        try await stream.finishSending()
    }
}
