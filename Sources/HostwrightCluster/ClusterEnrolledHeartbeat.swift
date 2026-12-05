import Foundation
import HostwrightControlPlane
import HostwrightState
import Synchronization

package enum ClusterEnrolledHeartbeat {
    package typealias EventHandler = @Sendable (Data, ClusterLinkWorkerSession) async throws -> Data
    package static let eventRequestMarker: UInt8 = 49
    package static let maximumEventRequestBytes = 4_096
    package static let maximumEventReplyBytes = ClusterRemoteEventPage.maximumEncodedBytes + maximumEventRequestBytes
    private static let eventStreamRequest = Data([16])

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

        package var authorityEpoch: UInt64 { membershipEpoch.value }

        package func requireEventAccess() throws { try requireUnfenced() }

        package func exchangeEvents(_ bytes: Data, timeout: Duration, maximumReplyBytes: Int) async throws -> Data {
            guard bytes.first == eventRequestMarker, bytes.count <= maximumEventRequestBytes,
                  (1...maximumEventReplyBytes).contains(maximumReplyBytes) else {
                throw ClusterEnrolledLinkError.invalidHandshake
            }
            return try await withQUICTimeout(timeout) {
                let stream = try await openStream(priority: .bulk)
                defer { stream.cancel() }
                try await stream.sendFrame(eventStreamRequest, maximumPayloadBytes: 1)
                try await stream.sendFrame(bytes, maximumPayloadBytes: maximumEventRequestBytes)
                try await stream.finishSending()
                guard let reply = try await stream.receiveFrame(maximumPayloadBytes: maximumReplyBytes),
                      try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else {
                    throw ClusterEnrolledLinkError.invalidHandshake
                }
                try requireUnfenced()
                return reply
            }
        }

        package func planSlice(_ request: ClusterWorkerPlanSliceRequest, timeout: Duration) async throws -> String {
            guard worker.identity.nodeID == ClusterNodeID(uuid: request.targetNodeUUID) else {
                throw ClusterEnrolledLinkError.unauthorizedPeer
            }
            return try await withQUICTimeout(timeout) {
                let stream = try await openStream()
                defer { stream.cancel() }
                let hash = try await ClusterWorkerPlanSliceWire.send(request, on: stream)
                try requireUnfenced()
                return hash
            }
        }

        package func executeSlice(
            _ request: ClusterWorkerPlanSliceRequest, confirmation: String, timeout: Duration
        ) async throws -> ClusterWorkerExecuteSliceResult {
            guard worker.identity.nodeID == ClusterNodeID(uuid: request.targetNodeUUID) else {
                throw ClusterEnrolledLinkError.unauthorizedPeer
            }
            return try await withQUICTimeout(timeout) {
                let stream = try await openStream()
                defer { stream.cancel() }
                let result = try await ClusterWorkerExecuteSliceWire.send(request, confirmation: confirmation, on: stream)
                try requireUnfenced()
                return result
            }
        }

        package func deliverReadiness(_ request: ClusterWorkerReadinessDelivery, timeout: Duration) async throws {
            guard worker.identity.nodeID == ClusterNodeID(uuid: request.targetNodeUUID) else {
                throw ClusterEnrolledLinkError.unauthorizedPeer
            }
            try await withQUICTimeout(timeout) {
                let stream = try await openStream()
                defer { stream.cancel() }
                try await ClusterWorkerReadinessWire.send(request, on: stream)
                try requireUnfenced()
            }
        }

        package func collectReadiness(
            _ request: ClusterWorkerReadinessCollection, timeout: Duration
        ) async throws -> [ClusterDependencyFact] {
            guard worker.identity.nodeID == ClusterNodeID(uuid: request.targetNodeUUID) else {
                throw ClusterEnrolledLinkError.unauthorizedPeer
            }
            return try await withQUICTimeout(timeout) {
                let stream = try await openStream()
                defer { stream.cancel() }
                let facts = try await ClusterWorkerReadinessCollectionWire.send(request, on: stream)
                try requireUnfenced()
                return facts
            }
        }

        package func prepareRotation(timeout: Duration) async throws -> ClusterWorkerCertificateRotationRequest {
            guard case .prepared(let request) = try await rotation(.prepare, timeout: timeout) else {
                throw ClusterEnrolledLinkError.invalidHandshake
            }
            return request
        }

        package func stageRotation(
            _ certificates: ClusterWorkerEnrollmentCertificates, rotationUUID: UUID, timeout: Duration
        ) async throws {
            guard case .staged(let id) = try await rotation(.stage(rotationUUID, certificates), timeout: timeout),
                  id == rotationUUID else { throw ClusterEnrolledLinkError.invalidHandshake }
        }

        private func rotation(
            _ action: ClusterWorkerRotationWire.Action, timeout: Duration
        ) async throws -> ClusterWorkerRotationWire.Outcome {
            try await withQUICTimeout(timeout) {
                let stream = try await openStream()
                defer { stream.cancel() }
                let result = try await ClusterWorkerRotationWire.send(action, on: stream)
                try requireUnfenced()
                return result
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
                  worker.certificateSHA256 == intent.activeLeaves?.serverSHA256
                    || worker.certificateSHA256 == intent.rotation?.leaves.serverSHA256 else {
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

    package static func confirmRotation(
        _ rotationUUID: UUID, on link: ClusterQUICLink, controlIdentity: ClusterNodeAgentTransportIdentity,
        membershipEpoch: ClusterMembershipEpoch, timeout: Duration,
        publish: @escaping @Sendable (ClusterCertificatePeer) throws -> Void
    ) async throws {
        defer { link.cancel() }
        guard case .server(let worker) = link.authenticatedPeer else { throw ClusterEnrolledLinkError.unauthorizedPeer }
        try await withQUICTimeout(timeout) {
            try await ClusterEnrolledLinkHandshake.authenticateEnrolledSession(
                on: link, identity: controlIdentity, membershipEpoch: membershipEpoch, purpose: .rotation, timeout: timeout
            )
            try Task.checkCancellation()
            try publish(worker)
            let stream = try await link.openStream()
            defer { stream.cancel() }
            guard case .confirmed(let id) = try await ClusterWorkerRotationWire.send(.confirm(rotationUUID), on: stream),
                  id == rotationUUID else { throw ClusterEnrolledLinkError.invalidHandshake }
        }
    }

    package struct WorkerRotation: Sendable {
        let service: ClusterWorkerCertificateRotation
        let localMembershipEpoch: Int64
        let localServerSHA256: String
        let proofOnly: Bool

        package init(service: ClusterWorkerCertificateRotation, localMembershipEpoch: Int64, localServerSHA256: String, proofOnly: Bool) {
            self.service = service
            self.localMembershipEpoch = localMembershipEpoch
            self.localServerSHA256 = localServerSHA256
            self.proofOnly = proofOnly
        }
    }

    package static func serve(
        on link: ClusterQUICLink, timeout: Duration,
        authorityForEpoch: @escaping @Sendable (ClusterMembershipEpoch) throws -> ClusterSessionAuthority,
        sample: @escaping @Sendable () async throws -> ClusterNodeCapacityReport,
        removal: ClusterWorkerRemovalHandler? = nil, rotation: WorkerRotation? = nil,
        planSlice: (@Sendable (ClusterWorkerPlanSliceRequest, ClusterSessionHandoff) async throws -> String)? = nil,
        executeSlice: (@Sendable (ClusterWorkerPlanSliceRequest, String, ClusterSessionHandoff) async throws -> ClusterWorkerExecuteSliceResult)? = nil,
        deliverReadiness: (@Sendable (ClusterWorkerReadinessDelivery, ClusterSessionHandoff) async throws -> Void)? = nil,
        collectReadiness: (@Sendable (ClusterWorkerReadinessCollection, ClusterSessionHandoff) async throws -> [ClusterDependencyFact])? = nil,
        events: EventHandler? = nil
    ) async throws {
        do {
            let (session, purpose) = try await ClusterEnrolledLinkHandshake.acceptEnrolledSession(
                on: link, timeout: timeout, authorityForEpoch: authorityForEpoch,
                authorizePurpose: { purpose in
                    switch purpose {
                    case .heartbeat where rotation?.proofOnly == true, .rotation where rotation == nil:
                        throw ClusterEnrolledLinkError.unauthorizedPeer
                    default: break
                    }
                }
            )
            await withDiscardingTaskGroup { streams in
                for await stream in link.inboundStreams {
                    streams.addTask {
                        defer { stream.cancel() }
                        do {
                            let marker = try await withQUICTimeout(timeout) {
                                try await stream.receiveFrame(maximumPayloadBytes: 1)
                            }
                            let deadline: Duration = switch marker {
                            case ClusterWorkerExecuteSliceWire.marker: .seconds(300)
                            case ClusterWorkerReadinessCollectionWire.marker: .seconds(40)
                            default: timeout
                            }
                            try await withQUICTimeout(deadline) {
                                try await serveRequest(
                                    on: stream, marker: marker, link: link, session: session, purpose: purpose, sample: sample,
                                    removal: removal, rotation: rotation, planSlice: planSlice, executeSlice: executeSlice,
                                    deliverReadiness: deliverReadiness, collectReadiness: collectReadiness, events: events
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
        on stream: ClusterQUICStream, marker: Data?, link: ClusterQUICLink, session: ClusterLinkWorkerSession,
        purpose: ClusterEnrolledLinkHandshake.Purpose, sample: @escaping @Sendable () async throws -> ClusterNodeCapacityReport,
        removal: ClusterWorkerRemovalHandler?, rotation: WorkerRotation?,
        planSlice: (@Sendable (ClusterWorkerPlanSliceRequest, ClusterSessionHandoff) async throws -> String)?,
        executeSlice: ClusterWorkerExecuteSliceWire.Handler?, deliverReadiness: ClusterWorkerReadinessWire.Handler?,
        collectReadiness: ClusterWorkerReadinessCollectionWire.Handler?, events: EventHandler?
    ) async throws {
        switch marker {
        case capacityRequest where purpose == .heartbeat:
            try await serveReport(on: stream, session: session, sample: sample)
        case eventStreamRequest where purpose == .heartbeat:
            guard let events, let bytes = try await stream.receiveFrame(maximumPayloadBytes: maximumEventRequestBytes),
                  bytes.first == eventRequestMarker, try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else {
                throw ClusterEnrolledLinkError.invalidHandshake
            }
            let reply = try await events(bytes, session)
            try await stream.sendFrame(reply, maximumPayloadBytes: maximumEventReplyBytes)
            try await stream.finishSending()
        case ClusterWorkerPlanSliceWire.marker, ClusterWorkerPlanSliceWire.offerMarker:
            guard purpose == .heartbeat, let planSlice else { throw ClusterEnrolledLinkError.invalidHandshake }
            try await ClusterWorkerPlanSliceWire.serve(
                on: stream, session: session, isOffer: marker == ClusterWorkerPlanSliceWire.offerMarker, planner: planSlice
            )
        case ClusterWorkerExecuteSliceWire.marker where purpose == .heartbeat:
            guard let executeSlice else { throw ClusterEnrolledLinkError.invalidHandshake }
            try await ClusterWorkerExecuteSliceWire.serve(on: stream, session: session, handler: executeSlice)
        case ClusterWorkerReadinessWire.marker where purpose == .heartbeat:
            guard let deliverReadiness else { throw ClusterEnrolledLinkError.invalidHandshake }
            try await ClusterWorkerReadinessWire.serve(on: stream, session: session, handler: deliverReadiness)
        case ClusterWorkerReadinessCollectionWire.marker where purpose == .heartbeat:
            guard let collectReadiness else { throw ClusterEnrolledLinkError.invalidHandshake }
            try await ClusterWorkerReadinessCollectionWire.serve(on: stream, session: session, handler: collectReadiness)
        case ClusterWorkerRotationWire.marker:
            guard let rotation else { throw ClusterEnrolledLinkError.invalidHandshake }
            try await ClusterWorkerRotationWire.serve(
                on: stream, session: session, purpose: purpose, rotation: rotation.service,
                localMembershipEpoch: rotation.localMembershipEpoch, localServerSHA256: rotation.localServerSHA256
            )
        case ClusterWorkerRemovalWire.request where purpose != .rotation:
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
