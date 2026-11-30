import Foundation
import HostwrightControlPlane
import HostwrightState
import Synchronization

package enum ClusterEnrolledHeartbeat {
    package struct ControlSession: Sendable {
        fileprivate final class Admission: Sendable {
            let fenced = Mutex(false)
        }

        package let worker: ClusterCertificatePeer
        fileprivate let membershipEpoch: ClusterMembershipEpoch
        fileprivate let link: ClusterQUICLink
        fileprivate let admission = Admission()

        package func openStream(priority: ClusterLinkStreamPriority = .control) async throws -> ClusterQUICStream {
            try requireUnfenced()
            let stream = try await link.openStream(priority: priority)
            do {
                try requireUnfenced()
                return stream
            } catch {
                stream.cancel()
                throw error
            }
        }

        package func readCapacity(timeout: Duration) async throws -> ClusterNodeCapacityReport {
            try await withQUICTimeout(timeout) {
                let stream = try await openStream()
                defer { stream.cancel() }
                try await stream.sendFrame(capacityRequest, maximumPayloadBytes: 1)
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
                try requireUnfenced()
                return capacity
            }
        }

        package func removeWorker(_ intent: ClusterWorkerRemovalIntent, timeout: Duration) async throws {
            fence()
            defer { cancel() }
            try intent.validate()
            guard let previousEpoch = UInt64(exactly: intent.previousEpoch), membershipEpoch.value <= previousEpoch,
                  worker.identity.nodeID == ClusterNodeID(uuid: intent.workerUUID),
                  worker.identity.clusterID == ClusterID(uuid: intent.clusterUUID),
                  worker.identity.generation.value == UInt64(exactly: intent.authorityGeneration),
                  worker.authorityCertificateSHA256 == intent.authoritySHA256,
                  worker.certificateSHA256 == intent.activeLeaves?.serverSHA256 else {
                throw ClusterEnrolledLinkError.unauthorizedPeer
            }
            try await withQUICTimeout(timeout) {
                let stream = try await openRemovalStream()
                defer { stream.cancel() }
                try await ClusterWorkerRemovalWire.deliver(intent, on: stream)
            }
        }

        package func fence() {
            admission.fenced.withLock { fenced in
                guard !fenced else { return }
                fenced = true
                link.cancelCurrentStreams()
            }
        }

        package func cancel() {
            fence()
            link.cancel()
        }

        private func requireUnfenced() throws {
            guard admission.fenced.withLock({ !$0 }) else { throw ClusterEnrolledLinkError.unauthorizedPeer }
        }

        private func openRemovalStream() async throws -> ClusterQUICStream {
            while true {
                do {
                    return try await link.openStream()
                } catch ClusterQUICLinkError.streamLimit {
                    // Closed streams return their native QUIC credit asynchronously.
                    try await Task.sleep(for: .milliseconds(20))
                }
            }
        }
    }

    private static let capacityRequest = Data([2])
    private static let maximumReportBytes = ClusterNodeCapacityReport.maximumEncodedBytes

    package static func establishControl(
        on link: ClusterQUICLink, controlIdentity: ClusterNodeAgentTransportIdentity,
        membershipEpoch: ClusterMembershipEpoch, timeout: Duration
    ) async throws -> ControlSession {
        do {
            guard case .server(let worker) = link.authenticatedPeer else {
                throw ClusterEnrolledLinkError.unauthorizedPeer
            }
            try await ClusterEnrolledLinkHandshake.authenticateEnrolledSession(
                on: link, identity: controlIdentity, membershipEpoch: membershipEpoch, purpose: .heartbeat, timeout: timeout
            )
            return ControlSession(worker: worker, membershipEpoch: membershipEpoch, link: link)
        } catch {
            link.cancel()
            throw error
        }
    }

    package static func deliverRevokedRemoval(
        _ intent: ClusterWorkerRemovalIntent, on link: ClusterQUICLink,
        controlIdentity: ClusterNodeAgentTransportIdentity, timeout: Duration
    ) async throws {
        defer { link.cancel() }
        try intent.validate()
        guard let epoch = UInt64(exactly: intent.previousEpoch), case .server(let worker) = link.authenticatedPeer else {
            throw ClusterEnrolledLinkError.unauthorizedPeer
        }
        let membershipEpoch = ClusterMembershipEpoch(epoch)
        try await withQUICTimeout(timeout) {
            try await ClusterEnrolledLinkHandshake.authenticateEnrolledSession(
                on: link, identity: controlIdentity, membershipEpoch: membershipEpoch, purpose: .removal, timeout: timeout
            )
            let session = ControlSession(worker: worker, membershipEpoch: membershipEpoch, link: link)
            try await session.removeWorker(intent, timeout: timeout)
        }
    }

    package static func serve(
        on link: ClusterQUICLink, timeout: Duration,
        authorityForEpoch: @escaping @Sendable (ClusterMembershipEpoch) throws -> ClusterSessionAuthority,
        sample: @escaping @Sendable () async throws -> ClusterNodeCapacityReport,
        removal: ClusterWorkerRemovalHandler? = nil
    ) async throws {
        do {
            let (session, purpose) = try await ClusterEnrolledLinkHandshake.acceptEnrolledSession(
                on: link, timeout: timeout, authorityForEpoch: authorityForEpoch
            )
            await withDiscardingTaskGroup { streams in
                for await stream in link.inboundStreams {
                    streams.addTask {
                        defer { stream.cancel() }
                        do {
                            try await withQUICTimeout(timeout) {
                                try await serveRequest(
                                    on: stream, link: link, session: session, purpose: purpose, sample: sample, removal: removal
                                )
                            }
                        } catch {}
                    }
                }
                streams.cancelAll()
            }
            try await session.close()
        } catch {
            link.cancel()
            throw error
        }
    }

    private static func serveRequest(
        on stream: ClusterQUICStream, link: ClusterQUICLink, session: ClusterLinkWorkerSession,
        purpose: ClusterEnrolledLinkHandshake.Purpose, sample: @escaping @Sendable () async throws -> ClusterNodeCapacityReport, removal: ClusterWorkerRemovalHandler?
    ) async throws {
        switch try await stream.receiveFrame(maximumPayloadBytes: 1) {
        case capacityRequest where purpose == .heartbeat:
            try await serveReport(on: stream, session: session, sample: sample)
        case ClusterWorkerRemovalWire.request:
            guard let removal else { throw ClusterEnrolledLinkError.invalidHandshake }
            try await ClusterWorkerRemovalWire.receive(on: stream, link: link, session: session, handler: removal)
        default:
            throw ClusterEnrolledLinkError.invalidHandshake
        }
    }

    private static func serveReport(
        on stream: ClusterQUICStream, session: ClusterLinkWorkerSession,
        sample: @escaping @Sendable () async throws -> ClusterNodeCapacityReport
    ) async throws {
        guard try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else {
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
