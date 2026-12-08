import Foundation
import HostwrightControlPlane
import HostwrightRuntime

package struct ClusterWorkerReplicaExecQuery: Codable, Sendable {
    package let target: ClusterWorkerReadinessCollection
    package let arguments: [String]

    package init(target: ClusterWorkerReadinessCollection, arguments: [String]) {
        self.target = target
        self.arguments = arguments
    }

    fileprivate func validate() throws {
        try target.validate()
        guard target.targets.count == 1 else { throw ClusterEnrolledLinkError.invalidHandshake }
        try AppleContainerInteractiveExecutor.validateReplicaExecArguments(arguments)
    }
}

enum ClusterWorkerReplicaExecWire {
    static let selector = ClusterOperationSelector.replicaExec
    static let timeout = Duration.seconds(20)
    private static let maximumRequestBytes = 112 * 1_024
    private static let maximumReplyBytes = 200 * 1_024

    struct Reply: Codable {
        let requestUUID: UUID
        let clusterOperationUUID: UUID
        let result: RuntimeReplicaExecResult

        func validate(for request: ClusterWorkerReplicaExecQuery) throws {
            guard requestUUID == request.target.requestUUID, clusterOperationUUID == request.target.operationUUID else {
                throw ClusterEnrolledLinkError.invalidHandshake
            }
            try result.validate()
        }
    }

    static func decodeRequest(_ bytes: Data) throws -> ClusterWorkerReplicaExecQuery {
        let request = try ClusterCanonicalWireJSON.decode(ClusterWorkerReplicaExecQuery.self, from: bytes, limit: maximumRequestBytes)
        try request.validate()
        return request
    }

    static func decodeReply(_ bytes: Data) throws -> Reply {
        let reply = try ClusterCanonicalWireJSON.decode(Reply.self, from: bytes, limit: maximumReplyBytes)
        try reply.result.validate()
        return reply
    }

    static func serve(on stream: ClusterQUICStream, header: Data, link: ClusterQUICLink, session: ClusterLinkWorkerSession,
                      handler: ClusterEnrolledHeartbeat.ReplicaExecHandler) async throws {
        _ = try await session.verifiedHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        try await selector.acknowledge(header, on: stream)
        guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: maximumRequestBytes),
              try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else { throw ClusterEnrolledLinkError.invalidHandshake }
        let request = try decodeRequest(bytes)
        try selector.requireOperation(request.target.operationUUID, in: header)
        let now = try ClusterEnrolledLinkHandshake.milliseconds()
        let handoff = try await session.verifiedHandoff(nowMilliseconds: now)
        let requireLive = try await session.handoffValidator(for: link, nowMilliseconds: now)
        try requireLive()
        let result = try await handler(request, handoff, requireLive)
        try result.validate()
        let reply = Reply(requestUUID: request.target.requestUUID, clusterOperationUUID: request.target.operationUUID, result: result)
        let response = try ControlPlaneCanonicalJSON.encode(reply)
        try requireLive()
        try await stream.sendFrame(response, maximumPayloadBytes: maximumReplyBytes)
        try await stream.finishSending()
    }

    static func send(
        _ request: ClusterWorkerReplicaExecQuery, open: () async throws -> ClusterOperationSelector.Opened
    ) async throws -> RuntimeReplicaExecResult {
        try request.validate()
        let bytes = try ControlPlaneCanonicalJSON.encode(request)
        let opened = try await open()
        let stream = opened.stream
        defer { stream.cancel() }
        try opened.authorize()
        try await stream.sendFrame(bytes, maximumPayloadBytes: maximumRequestBytes)
        try await stream.finishSending()
        guard let response = try await stream.receiveFrame(maximumPayloadBytes: maximumReplyBytes),
              try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else { throw ClusterEnrolledLinkError.invalidHandshake }
        let reply = try decodeReply(response)
        try reply.validate(for: request)
        try opened.authorize()
        return reply.result
    }
}

extension ClusterEnrolledHeartbeat.ControlSession {
    package func executeReplicaCommand(
        _ request: ClusterWorkerReplicaExecQuery, authorize: @escaping @Sendable () throws -> Void
    ) async throws -> RuntimeReplicaExecResult {
        guard worker.identity.nodeID == ClusterNodeID(uuid: request.target.targetNodeUUID) else {
            throw ClusterEnrolledLinkError.unauthorizedPeer
        }
        return try await withQUICTimeout(ClusterWorkerReplicaExecWire.timeout) {
            try await ClusterWorkerReplicaExecWire.send(request) {
                try await openOperationStream(.replicaExec, operation: request.target.operationUUID, authorize: authorize)
            }
        }
    }
}
