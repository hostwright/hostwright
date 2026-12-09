import Foundation
import HostwrightControlPlane
import HostwrightCore
import HostwrightState

extension ClusterEnrolledHeartbeat {
    static func serveReport(
        on stream: ClusterQUICStream, session: ClusterLinkWorkerSession, versioned: Bool, header: Data = Data(),
        sample: @escaping @Sendable () async throws -> ClusterNodeCapacityReport,
        recordLinkState: (@Sendable (LinkState, UUID) -> Void)?
    ) async throws {
        guard try await stream.receiveFrame(maximumPayloadBytes: capacityHeaderBytes) == nil else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        _ = try await session.verifiedHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        let capacity = try await sample()
        _ = try await session.verifiedHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        let release = versioned ? capacity.productVersion ?? HostwrightIdentity.version : nil
        let report = try ClusterNodeCapacityReport(
            capacity: capacity.capacity, pressure: capacity.pressure, productVersion: release
        )
        let bytes = try ControlPlaneCanonicalJSON.encode(report)
        try await stream.sendFrame(header + bytes, maximumPayloadBytes: maximumReportBytes)
        try await stream.finishSending()
        if let recordLinkState, let operationUUID = await session.authenticatedOperationUUID {
            recordLinkState(.heartbeatServed, operationUUID)
        }
    }
}
