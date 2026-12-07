import Foundation

extension ClusterEnrolledHeartbeat {
    static let restoreInventoryRequest = Data([54])
    static let maximumRestoreRequestBytes = 4_096
    package static let maximumRestoreReplyBytes = 32_768

    package static func readRestoreInventory(
        _ request: Data, on link: ClusterQUICLink, controlIdentity: ClusterNodeAgentTransportIdentity,
        restoredEpoch: ClusterMembershipEpoch, timeout: Duration
    ) async throws -> Data {
        defer { link.cancel() }
        guard (1...maximumRestoreRequestBytes).contains(request.count) else { throw ClusterEnrolledLinkError.invalidHandshake }
        return try await withQUICTimeout(timeout) {
            try await ClusterEnrolledLinkHandshake.authenticateEnrolledSession(
                on: link, identity: controlIdentity, membershipEpoch: restoredEpoch, purpose: .restoreInventory, timeout: timeout
            )
            let stream = try await link.openStream()
            defer { stream.cancel() }
            try await stream.sendFrame(restoreInventoryRequest, maximumPayloadBytes: 1)
            try await stream.sendFrame(request, maximumPayloadBytes: maximumRestoreRequestBytes)
            try await stream.finishSending()
            guard let reply = try await stream.receiveFrame(maximumPayloadBytes: maximumRestoreReplyBytes),
                  try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else {
                throw ClusterEnrolledLinkError.invalidHandshake
            }
            return reply
        }
    }
}
