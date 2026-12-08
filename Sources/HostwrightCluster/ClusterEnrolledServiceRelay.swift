import Foundation

package enum ClusterServiceRelayWire {
    static let selector = ClusterOperationSelector.serviceRelay
    package static let maximumOpenBytes = 2_048
    package static let maximumReplyBytes = 512

    package static func open(
        _ request: Request, on link: ClusterQUICLink, authorize: @escaping @Sendable () throws -> Void
    ) async throws -> (stream: ClusterQUICStream, traced: Bool, authorize: @Sendable () throws -> Void) {
        let opened = try await link.openOperationStream(selector, operation: request.operationUUID, authorize: authorize)
        return (opened.stream, opened.traced, opened.authorize)
    }

    package static func receiveRequest(
        on stream: ClusterQUICStream, requiresTrace: Bool, authorize: @escaping @Sendable () throws -> Void
    ) async throws -> (Request, Data, traced: Bool) {
        guard let header = try await stream.receiveFrame(maximumPayloadBytes: ClusterOperationSelector.maximumBytes),
              !requiresTrace || header != selector.legacy else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        try authorize()
        try await selector.acknowledge(header, on: stream)
        guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: maximumOpenBytes) else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        let request = try Request.decode(bytes, selector: header)
        try authorize()
        return (request, bytes, header != selector.legacy)
    }

    package struct Request: Codable, Sendable {
        package let requestUUID: UUID
        package let projectUUID: UUID
        package let operationUUID: UUID
        package let sourceAssignmentUUID: UUID
        package let destinationNodeUUID: UUID
        package let placementID: UUID
        package let service: String
        package let port: UInt16
        package let release: String

        package init(
            requestUUID: UUID, projectUUID: UUID, operationUUID: UUID, sourceAssignmentUUID: UUID,
            destinationNodeUUID: UUID, placementID: UUID, service: String, port: UInt16, release: String
        ) {
            self.requestUUID = requestUUID
            self.projectUUID = projectUUID
            self.operationUUID = operationUUID
            self.sourceAssignmentUUID = sourceAssignmentUUID
            self.destinationNodeUUID = destinationNodeUUID
            self.placementID = placementID
            self.service = service
            self.port = port
            self.release = release
        }

        package static func decode(_ bytes: Data) throws -> Self {
            try ClusterCanonicalWireJSON.decode(Self.self, from: bytes, limit: maximumOpenBytes)
        }

        static func decode(_ bytes: Data, selector: Data) throws -> Self {
            let request = try decode(bytes)
            try ClusterServiceRelayWire.selector.requireOperation(request.operationUUID, in: selector)
            return request
        }
    }

    package struct Reply: Codable, Sendable {
        package let requestUUID: UUID
        package let requestDigest: Data
        package let operationUUID: UUID

        package init(requestUUID: UUID, requestDigest: Data, operationUUID: UUID) {
            self.requestUUID = requestUUID
            self.requestDigest = requestDigest
            self.operationUUID = operationUUID
        }

        package static func decode(_ bytes: Data) throws -> Self {
            try ClusterCanonicalWireJSON.decode(Self.self, from: bytes, limit: maximumReplyBytes,
                                                invalid: ClusterEnrolledLinkError.unauthorizedPeer)
        }
    }
}

extension ClusterEnrolledHeartbeat {
    package typealias WorkerRelayRegistration = @Sendable (
        ClusterQUICLink, ClusterSessionHandoff, @escaping @Sendable () throws -> Void
    ) throws -> (@Sendable () -> Void)

    static func registerRelay(
        _ register: WorkerRelayRegistration?, link: ClusterQUICLink, session: ClusterLinkWorkerSession
    ) async throws -> (@Sendable () -> Void)? {
        guard let register else { return nil }
        let now = try ClusterEnrolledLinkHandshake.milliseconds()
        let handoff = try await session.verifiedHandoff(nowMilliseconds: now)
        let requireLive = try await session.handoffValidator(for: link, nowMilliseconds: now)
        return try register(link, handoff, requireLive)
    }
}

extension ClusterEnrolledHeartbeat.ControlSession {
    static func relayTask(
        link: ClusterQUICLink, authorize: @escaping @Sendable () throws -> Void,
        serve: @escaping @Sendable (ClusterQUICStream) async throws -> Void
    ) -> Task<Void, Never> {
        Task {
            await withDiscardingTaskGroup { requests in
                for await stream in link.inboundStreams {
                    requests.addTask {
                        defer { stream.cancel() }
                        do {
                            try Task.checkCancellation()
                            try authorize()
                            try await serve(stream)
                        } catch {}
                    }
                }
                requests.cancelAll()
            }
        }
    }
}
