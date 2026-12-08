import Foundation

extension ClusterEnrolledHeartbeat {
    static let restoreInventoryRequest = Data([54])

    package static func readRestoreInventory(
        _ request: Data, on link: ClusterQUICLink, controlIdentity: ClusterNodeAgentTransportIdentity,
        restoredEpoch: ClusterMembershipEpoch, timeout: Duration
    ) async throws -> Data {
        defer { link.cancel() }
        let requestLimit = ClusterRestoreInventoryWire.maximumRequestBytes
        guard (1...requestLimit).contains(request.count) else { throw ClusterEnrolledLinkError.invalidHandshake }
        return try await withQUICTimeout(timeout) {
            try await ClusterEnrolledLinkHandshake.authenticateEnrolledSession(
                on: link, identity: controlIdentity, membershipEpoch: restoredEpoch, purpose: .restoreInventory, timeout: timeout
            )
            let stream = try await link.openStream()
            defer { stream.cancel() }
            try await stream.sendFrame(restoreInventoryRequest, maximumPayloadBytes: 1)
            try await stream.sendFrame(request, maximumPayloadBytes: requestLimit)
            try await stream.finishSending()
            guard let reply = try await stream.receiveFrame(maximumPayloadBytes: ClusterRestoreInventoryWire.maximumReplyBytes),
                  try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else {
                throw ClusterEnrolledLinkError.invalidHandshake
            }
            return reply
        }
    }
}
