import Foundation
import HostwrightControlPlane
import HostwrightState

package enum ClusterEnrolledHeartbeat {
    package struct ControlSession: Sendable {
        package let worker: ClusterCertificatePeer
        fileprivate let link: ClusterQUICLink

        package func readCapacity(timeout: Duration) async throws -> ClusterNodeCapacityReport {
            do {
                return try await withQUICTimeout(timeout) {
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
                    return capacity
                }
            } catch {
                cancel()
                throw error
            }
        }

        package func cancel() { link.cancel() }
    }

    private static let request = Data([2])
    private static let maximumReportBytes = ClusterNodeCapacityReport.maximumEncodedBytes

    package static func establishControl(
        on link: ClusterQUICLink, controlIdentity: ClusterNodeAgentTransportIdentity,
        membershipEpoch: ClusterMembershipEpoch, timeout: Duration
    ) async throws -> ControlSession {
        do {
            guard case .server(let worker) = link.authenticatedPeer else {
                throw ClusterEnrolledLinkError.unauthorizedPeer
            }
            try await ClusterEnrolledLinkHandshake.authenticateHeartbeat(
                on: link, identity: controlIdentity, membershipEpoch: membershipEpoch, timeout: timeout
            )
            return ControlSession(worker: worker, link: link)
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
            let session = try await ClusterEnrolledLinkHandshake.acceptHeartbeat(
                on: link, timeout: timeout, authorityForEpoch: authorityForEpoch
            )
            do {
                for await stream in link.inboundStreams {
                    try Task.checkCancellation()
                    try await withQUICTimeout(timeout) {
                        try await serveReport(on: stream, session: session, sample: sample)
                    }
                }
                try await session.close()
            } catch {
                try? await session.close()
                throw error
            }
        } catch {
            link.cancel()
            throw error
        }
    }

    private static func serveReport(
        on stream: ClusterQUICStream, session: ClusterLinkWorkerSession,
        sample: @escaping @Sendable () async throws -> ClusterNodeCapacityReport
    ) async throws {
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
