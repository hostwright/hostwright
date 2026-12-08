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
    static let selector = ClusterOperationSelector.replicaLogs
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
        _ query: ClusterWorkerReplicaLogsQuery, open: () async throws -> ClusterOperationSelector.Opened
    ) async throws -> ClusterReplicaLogRead {
        try query.validate()
        let request = try ControlPlaneCanonicalJSON.encode(query)
        let opened = try await open()
        let stream = opened.stream
        defer { stream.cancel() }
        try opened.authorize()
        try await stream.sendFrame(request, maximumPayloadBytes: maximumRequest)
        try await stream.finishSending()
        guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: maximumReply),
              try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else { throw ClusterEnrolledLinkError.invalidHandshake }
        let envelope = try decodeReply(bytes)
        try envelope.validate(for: query)
        try opened.authorize()
        return envelope.read
    }

    static func decodeRequest(_ bytes: Data) throws -> ClusterWorkerReplicaLogsQuery {
        let query = try ClusterCanonicalWireJSON.decode(ClusterWorkerReplicaLogsQuery.self, from: bytes, limit: maximumRequest)
        try query.validate()
        return query
    }

    static func decodeReply(_ bytes: Data) throws -> Envelope {
        try ClusterCanonicalWireJSON.decode(Envelope.self, from: bytes, limit: maximumReply)
    }

    static func serve(
        on stream: ClusterQUICStream, header: Data, link: ClusterQUICLink, session: ClusterLinkWorkerSession, handler: ClusterEnrolledHeartbeat.ReplicaLogsHandler
    ) async throws {
        _ = try await session.verifiedHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        try await selector.acknowledge(header, on: stream)
        guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: maximumRequest),
              try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else { throw ClusterEnrolledLinkError.invalidHandshake }
        let query = try decodeRequest(bytes)
        try selector.requireOperation(query.target.operationUUID, in: header)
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
