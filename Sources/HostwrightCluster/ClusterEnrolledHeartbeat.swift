import Foundation
import HostwrightControlPlane
import HostwrightState

package enum ClusterEnrolledHeartbeat {
    package struct Response: Sendable {
        package let worker: ClusterCertificatePeer
        package let capacity: ClusterNodeCapacityReport
    }

    private static let request = Data([2])
    private static let maximumReportBytes = ClusterNodeCapacityReport.maximumEncodedBytes

    package static func fetch(
        on link: ClusterQUICLink, controlIdentity: ClusterNodeAgentTransportIdentity,
        membershipEpoch: ClusterMembershipEpoch, timeout: Duration
    ) async throws -> Response {
        do {
            return try await withQUICTimeout(timeout) {
                try await ClusterEnrolledLinkHandshake.authenticateHeartbeat(
                    on: link, identity: controlIdentity, membershipEpoch: membershipEpoch, timeout: timeout
                )
                guard case .server(let worker) = link.authenticatedPeer else {
                    throw ClusterEnrolledLinkError.unauthorizedPeer
                }
                let stream = try await link.openStream()
                defer { stream.cancel() }
                try await stream.sendFrame(request, maximumPayloadBytes: request.count)
                try await stream.finishSending()
                guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: maximumReportBytes),
                      try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else {
                    throw ClusterEnrolledLinkError.invalidHandshake
                }
                let capacity = try JSONDecoder().decode(ClusterNodeCapacityReport.self, from: bytes)
                guard capacity.capacity.nodeID.uuidString.lowercased() == worker.identity.nodeID.rawValue,
                      try ControlPlaneCanonicalJSON.encode(capacity) == bytes else {
                    throw ClusterEnrolledLinkError.unauthorizedPeer
                }
                return Response(worker: worker, capacity: capacity)
            }
        } catch {
            link.cancel()
            throw error
        }
    }

    package static func serve(
        on link: ClusterQUICLink, timeout: Duration,
        authorityForEpoch: @escaping @Sendable (ClusterMembershipEpoch) throws -> ClusterSessionAuthority,
        sample: @escaping @Sendable () async throws -> ClusterNodeCapacityReport
    ) async throws {
        do {
            try await withQUICTimeout(timeout) {
                let session = try await ClusterEnrolledLinkHandshake.acceptHeartbeat(
                    on: link, timeout: timeout, authorityForEpoch: authorityForEpoch
                )
                do {
                    try await serveReport(on: link, session: session, sample: sample)
                    try await session.close()
                } catch {
                    try? await session.close()
                    throw error
                }
            }
        } catch {
            link.cancel()
            throw error
        }
    }

    private static func serveReport(
        on link: ClusterQUICLink, session: ClusterLinkWorkerSession,
        sample: @escaping @Sendable () async throws -> ClusterNodeCapacityReport
    ) async throws {
        var streams = link.inboundStreams.makeAsyncIterator()
        guard let stream = await streams.next() else { throw ClusterEnrolledLinkError.invalidHandshake }
        defer { stream.cancel() }
        guard try await stream.receiveFrame(maximumPayloadBytes: request.count) == request,
              try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        _ = try await session.verifiedHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        let capacity = try await sample()
        _ = try await session.verifiedHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        let bytes = try ControlPlaneCanonicalJSON.encode(capacity)
        try await stream.sendFrame(bytes, maximumPayloadBytes: maximumReportBytes)
        try await stream.finishSending()
    }
}
