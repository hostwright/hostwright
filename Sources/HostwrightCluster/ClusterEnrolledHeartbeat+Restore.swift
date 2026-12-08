import Foundation

extension ClusterEnrolledHeartbeat {
    package static func readRestoreInventory(
        _ request: Data, on link: ClusterQUICLink, controlIdentity: ClusterNodeAgentTransportIdentity,
        restoredEpoch: ClusterMembershipEpoch, timeout: Duration
    ) async throws -> Data {
        defer { link.cancel() }
        let requestLimit = ClusterRestoreInventoryWire.maximumRequestBytes
        let decoded = try ClusterRestoreInventoryWire.Request.decode(request)
        return try await withQUICTimeout(timeout) {
            try await ClusterEnrolledLinkHandshake.authenticateEnrolledSession(
                on: link, identity: controlIdentity, membershipEpoch: restoredEpoch, purpose: .restoreInventory, timeout: timeout
            )
            let opened = try await link.openOperationStream(.restoreInventory, operation: decoded.scope.recoveryUUID, priority: .control) {
                try Task.checkCancellation()
            }
            let stream = opened.stream
            defer { stream.cancel() }
            try opened.authorize()
            try await stream.sendFrame(request, maximumPayloadBytes: requestLimit)
            try await stream.finishSending()
            guard let reply = try await stream.receiveFrame(maximumPayloadBytes: ClusterRestoreInventoryWire.maximumReplyBytes),
                  try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else {
                throw ClusterEnrolledLinkError.invalidHandshake
            }
            try opened.authorize()
            try ClusterRestoreInventoryWire.Reply.decode(reply).requireMatching(decoded)
            return reply
        }
    }

    static func serveRestoreInventory(
        on stream: ClusterQUICStream, selector: Data, session: ClusterLinkWorkerSession,
        handler: @Sendable (Data, ClusterLinkWorkerSession) async throws -> Data
    ) async throws {
        _ = try await session.verifiedHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        try await ClusterOperationSelector.restoreInventory.acknowledge(selector, on: stream)
        guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: ClusterRestoreInventoryWire.maximumRequestBytes),
              try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        let request = try ClusterRestoreInventoryWire.Request.decode(bytes, selector: selector)
        let reply = try await handler(bytes, session)
        try ClusterRestoreInventoryWire.Reply.decode(reply).requireMatching(request)
        try await stream.sendFrame(reply, maximumPayloadBytes: ClusterRestoreInventoryWire.maximumReplyBytes)
        try await stream.finishSending()
    }
}
