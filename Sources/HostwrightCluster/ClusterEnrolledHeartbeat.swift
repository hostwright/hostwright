import Foundation
import HostwrightRuntime
import HostwrightControlPlane
import HostwrightCore
import HostwrightState
import Synchronization

package enum ClusterEnrolledHeartbeat {
    package enum LinkState: Sendable {
        case connected, heartbeatServed, disconnected
    }

    package typealias ServiceHandler = @Sendable (
        ClusterWorkerServiceStreamRequest, ClusterSessionHandoff, @escaping @Sendable () throws -> Void
    ) async throws -> (@Sendable (ClusterQUICStream) async throws -> Void)

    package struct ControlSession: Sendable {
        package struct CapacityObservation: Sendable {
            package let report: ClusterNodeCapacityReport
            fileprivate let startedAt: ContinuousClock.Instant
            fileprivate let receivedAt: ContinuousClock.Instant
        }
        package struct HeartbeatSample: Sendable {
            package let roundTripMilliseconds: UInt64?
            package let heartbeatAgeMilliseconds: UInt64?
            package let bytesTransferred: UInt64?
            package let openStreams: UInt32?
            fileprivate let cumulativePayloadBytes: UInt64?
        }
        fileprivate final class Admission: Sendable {
            struct State {
                var fenced = false
                var serviceRelay: Task<Void, Never>?
                var workerEventFormat = ClusterWorkerEventsWire.Format.legacy
                var measuredWorkerRelease: String?
                var lastAcceptedHeartbeat: ContinuousClock.Instant?
                var lastSample: ContinuousClock.Instant?
                var publishedPayloadBytes: UInt64 = 0
            }

            let state = Mutex(State())
        }
        package let worker: ClusterCertificatePeer
        package let clusterOperationUUID: UUID
        fileprivate let controlNodeID: ClusterNodeID
        fileprivate let membershipEpoch: ClusterMembershipEpoch
        fileprivate let link: ClusterQUICLink
        package var requiresTracedOperations: Bool { link.tracesHandshake }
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
        package func receiveServiceRelays(_ serve: @escaping @Sendable (ClusterQUICStream) async throws -> Void) {
            admission.state.withLock { state in
                guard !state.fenced, state.serviceRelay == nil else { return }
                state.serviceRelay = Self.relayTask(link: link, authorize: requireUnfenced, serve: serve)
            }
        }

        func requireSecretWorker() throws {
            try admission.state.withLock { state in
                guard !state.fenced else { throw ClusterEnrolledLinkError.unauthorizedPeer }
                guard state.measuredWorkerRelease == HostwrightIdentity.version else { throw ClusterNodeSessionError.versionSkew }
            }
        }
        package func readCapacity(timeout: Duration) async throws -> ClusterNodeCapacityReport {
            let request = requiresTracedOperations ? tracedCapacityRequest : capacityRequest
            return try await withQUICTimeout(timeout) { try await readReport(request: request).report }
        }
        package func readCompatibleCapacity(timeout: Duration) async throws -> ClusterNodeCapacityReport {
            try await readMeasuredCompatibleCapacity(timeout: timeout).report
        }

        package func readMeasuredCompatibleCapacity(timeout: Duration) async throws -> CapacityObservation {
            try await withQUICTimeout(timeout) {
                if link.tracesHandshake { return try await readReport(request: tracedCapacityRequest) }
                for request in [tracedCapacityRequest, versionedCapacityRequest] {
                    do {
                        return try await readReport(request: request)
                    } catch ClusterEnrolledLinkError.unauthorizedPeer {
                        throw ClusterEnrolledLinkError.unauthorizedPeer
                    } catch is ClusterLinkFrameError {
                        throw ClusterEnrolledLinkError.unauthorizedPeer
                    } catch {
                        try Task.checkCancellation()
                    }
                }
                return try await readReport(request: capacityRequest)
            }
        }

        private func readReport(request: Data) async throws -> CapacityObservation {
            let stream = try await openStream()
            defer { stream.cancel() }
            let startedAt = ContinuousClock.now
            let traced = request == tracedCapacityRequest
            let header = traced ? capacityHeader(clusterOperationUUID) : request
            try await stream.sendFrame(header, maximumPayloadBytes: capacityHeaderBytes)
            try await stream.finishSending()
            let limit = ClusterNodeCapacityReport.maximumEncodedBytes + (traced ? capacityHeaderBytes : 0)
            guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: limit) else {
                throw ClusterEnrolledLinkError.invalidHandshake
            }
            let receivedAt = ContinuousClock.now
            let payload: Data
            if traced {
                guard bytes.starts(with: header) else { throw ClusterEnrolledLinkError.unauthorizedPeer }
                payload = bytes.dropFirst(header.count)
            } else {
                payload = bytes
            }
            do {
                guard try await stream.receiveFrame(maximumPayloadBytes: capacityHeaderBytes) == nil,
                      let capacity = try? decodeCapacity(payload),
                      capacity.capacity.nodeID.uuidString.lowercased() == worker.identity.nodeID.rawValue,
                      (request != capacityRequest) == (capacity.productVersion != nil) else {
                    throw ClusterEnrolledLinkError.unauthorizedPeer
                }
                try requireUnfenced()
                return CapacityObservation(report: capacity, startedAt: startedAt, receivedAt: receivedAt)
            } catch {
                try Task.checkCancellation()
                throw ClusterEnrolledLinkError.unauthorizedPeer
            }
        }

        package func sampleAcceptedHeartbeat(_ observation: CapacityObservation, at sampleAt: ContinuousClock.Instant?) -> HeartbeatSample? {
            let now = sampleAt ?? observation.receivedAt
            return admission.state.withLock { state in
                guard !state.fenced, !Task.isCancelled, state.lastAcceptedHeartbeat.map({ $0 < now }) ?? true else { return nil }
                let age = state.lastAcceptedHeartbeat.map { $0.duration(to: now) }
                state.lastAcceptedHeartbeat = now
                state.measuredWorkerRelease = observation.report.productVersion
                guard state.lastSample.map({ $0.duration(to: now) >= .seconds(60) }) ?? true else { return nil }
                state.lastSample = now
                let measurement = link.applicationMeasurement()
                return HeartbeatSample(
                    roundTripMilliseconds: milliseconds(observation.startedAt.duration(to: observation.receivedAt)),
                    heartbeatAgeMilliseconds: age.flatMap(milliseconds),
                    bytesTransferred: measurement.map { $0.payloadBytes - state.publishedPayloadBytes },
                    openStreams: measurement?.openStreams, cumulativePayloadBytes: measurement?.payloadBytes
                )
            }
        }

        package func recordPublishedHeartbeatSample(_ sample: HeartbeatSample) {
            guard let bytes = sample.cumulativePayloadBytes else { return }
            admission.state.withLock { $0.publishedPayloadBytes = max($0.publishedPayloadBytes, bytes) }
        }

        package func takeRemainingPayloadBytes() -> UInt64? {
            admission.state.withLock { state in
                guard state.fenced, let bytes = link.endApplicationMeasurements(),
                      bytes > state.publishedPayloadBytes else { return nil }
                return bytes - state.publishedPayloadBytes
            }
        }

        private func milliseconds(_ duration: Duration) -> UInt64? {
            UInt64(exactly: (duration / .milliseconds(1)).rounded(.down))
        }

        package func planSlice(
            _ request: ClusterWorkerPlanSliceRequest, timeout: Duration,
            recorder: (any ControlSecurityAuditRecording)? = nil, subject: String? = nil,
            authorize: @escaping @Sendable () throws -> Void = {}
        ) async throws -> String {
            guard worker.identity.nodeID == ClusterNodeID(uuid: request.targetNodeUUID) else {
                throw ClusterEnrolledLinkError.unauthorizedPeer
            }
            return try await withQUICTimeout(timeout) {
                let requireCurrent: @Sendable () throws -> Void = {
                    try requireUnfenced()
                    try authorize()
                }
                let audit = recorder.flatMap { recorder in
                    subject.map { ClusterExecutionWireAudit(recorder: recorder, subject: $0, side: .control) }
                }
                return try await ClusterWorkerPlanSliceWire.send(request, audit: audit, authorize: requireCurrent) {
                    try await openOperationStream($0, operation: request.operationUUID, priority: .control, authorize: requireCurrent)
                }
            }
        }

        package func executeSlice(
            _ request: ClusterWorkerPlanSliceRequest, confirmation: String, timeout: Duration,
            recorder: (any ControlSecurityAuditRecording)? = nil, subject: String? = nil,
            authorize: @escaping @Sendable () throws -> Void = {}
        ) async throws -> ClusterWorkerExecuteSliceResult {
            guard worker.identity.nodeID == ClusterNodeID(uuid: request.targetNodeUUID) else {
                throw ClusterEnrolledLinkError.unauthorizedPeer
            }
            return try await withQUICTimeout(timeout) {
                let requireCurrent: @Sendable () throws -> Void = {
                    try requireUnfenced()
                    try authorize()
                }
                let audit = recorder.flatMap { recorder in
                    subject.map { ClusterExecutionWireAudit(recorder: recorder, subject: $0, side: .control) }
                }
                return try await ClusterWorkerExecuteSliceWire.send(request, confirmation: confirmation, audit: audit, authorize: requireCurrent) {
                    try await openOperationStream(.executeSlice, operation: request.operationUUID, priority: .control, authorize: requireCurrent)
                }
            }
        }

        package func deliverReadiness(
            _ request: ClusterWorkerReadinessDelivery, timeout: Duration,
            recorder: (any ControlSecurityAuditRecording)? = nil, subject: String? = nil,
            authorize: @escaping @Sendable () throws -> Void
        ) async throws {
            guard worker.identity.nodeID == ClusterNodeID(uuid: request.targetNodeUUID) else {
                throw ClusterEnrolledLinkError.unauthorizedPeer
            }
            try await withQUICTimeout(timeout) {
                let requireCurrent: @Sendable () throws -> Void = {
                    try requireUnfenced()
                    try authorize()
                }
                let audit = recorder.flatMap { recorder in
                    subject.map { ClusterExecutionWireAudit(recorder: recorder, subject: $0, side: .control) }
                }
                try await ClusterWorkerReadinessWire.send(request, audit: audit, requireLive: requireCurrent) {
                    try await openOperationStream(.readinessDelivery, operation: request.operationUUID, priority: .control, authorize: requireCurrent)
                }
            }
        }

        package func collectReadiness(
            _ request: ClusterWorkerReadinessCollection, timeout: Duration,
            recorder: (any ControlSecurityAuditRecording)? = nil, subject: String? = nil,
            authorize: @escaping @Sendable () throws -> Void
        ) async throws -> [ClusterDependencyFact] {
            guard worker.identity.nodeID == ClusterNodeID(uuid: request.targetNodeUUID) else {
                throw ClusterEnrolledLinkError.unauthorizedPeer
            }
            return try await withQUICTimeout(timeout) {
                let requireCurrent: @Sendable () throws -> Void = {
                    try requireUnfenced()
                    try authorize()
                }
                let audit = recorder.flatMap { recorder in
                    subject.map { ClusterExecutionWireAudit(recorder: recorder, subject: $0, side: .control) }
                }
                return try await ClusterWorkerReadinessCollectionWire.send(request, audit: audit, requireLive: requireCurrent) {
                    try await openOperationStream(.readinessCollection, operation: request.operationUUID, priority: .control, authorize: requireCurrent)
                }
            }
        }

        package func observeReplicas(
            _ request: ClusterWorkerReadinessCollection, timeout: Duration,
            recorder: (any ControlSecurityAuditRecording)? = nil, subject: String? = nil,
            authorize: @escaping @Sendable () throws -> Void
        ) async throws -> [ClusterReplicaObservation] {
            guard worker.identity.nodeID == ClusterNodeID(uuid: request.targetNodeUUID) else {
                throw ClusterEnrolledLinkError.unauthorizedPeer
            }
            return try await withQUICTimeout(timeout) {
                let requireCurrent: @Sendable () throws -> Void = {
                    try requireUnfenced()
                    try authorize()
                }
                let audit = recorder.flatMap { recorder in
                    subject.map { ClusterExecutionWireAudit(recorder: recorder, subject: $0, side: .control) }
                }
                return try await ClusterWorkerReplicaObservationWire.send(request, audit: audit, authorize: requireCurrent) {
                    try await openOperationStream(.replicaObservation, operation: request.operationUUID,
                                                  priority: .control, authorize: requireCurrent)
                }
            }
        }

        package func readReplicaLogs(
            _ query: ClusterWorkerReplicaLogsQuery, timeout: Duration, authorize: @escaping @Sendable () throws -> Void
        ) async throws -> ClusterReplicaLogRead {
            guard worker.identity.nodeID == ClusterNodeID(uuid: query.target.targetNodeUUID) else {
                throw ClusterEnrolledLinkError.unauthorizedPeer
            }
            return try await withQUICTimeout(timeout) {
                try await ClusterWorkerReplicaLogsWire.send(query) {
                    try await openOperationStream(.replicaLogs, operation: query.target.operationUUID, authorize: authorize)
                }
            }
        }

        package func collectEvents(_ query: ClusterWorkerEventsQuery, timeout: Duration, authorize: @escaping @Sendable () throws -> Void = {}) async throws -> ClusterWorkerEventsReply {
            guard worker.identity.nodeID == ClusterNodeID(uuid: query.targetNodeUUID) else {
                throw ClusterEnrolledLinkError.unauthorizedPeer
            }
            return try await withQUICTimeout(timeout) {
                let formats = link.tracesHandshake ? [.frameTrace] : Array(ClusterWorkerEventsWire.Format.allCases.reversed())
                for format in formats {
                    guard admission.state.withLock({ format >= $0.workerEventFormat }) else { break }
                    do {
                        try authorize()
                        let stream = try await openStream(priority: .bulk)
                        defer { stream.cancel() }
                        let reply = try await ClusterWorkerEventsWire.send(query, on: stream, operation: clusterOperationUUID, format: format) {
                            try requireUnfenced()
                            try authorize()
                        }
                        let accepted = admission.state.withLock { state in
                            guard format >= state.workerEventFormat else { return false }
                            state.workerEventFormat = format
                            return true
                        }
                        guard accepted else { break }
                        try requireUnfenced()
                        return reply
                    } catch ClusterWorkerEventsWire.TraceUnavailable.noReply where format != .legacy {
                        try Task.checkCancellation()
                    }
                }
                throw ClusterWorkerEventsWire.TraceUnavailable.noReply
            }
        }

        func openOperationStream(
            _ selector: ClusterOperationSelector, operation: UUID, priority: ClusterLinkStreamPriority = .bulk,
            authorize: @escaping @Sendable () throws -> Void
        ) async throws -> ClusterOperationSelector.Opened {
            try await link.openOperationStream(selector, operation: operation, priority: priority) {
                try requireUnfenced()
                try authorize()
            }
        }

        package func prepareRotation(
            timeout: Duration, recorder: (any ControlSecurityAuditRecording)? = nil
        ) async throws -> ClusterWorkerCertificateRotationRequest {
            guard case .prepared(let request) = try await rotation(.prepare, timeout: timeout, recorder: recorder) else {
                throw ClusterEnrolledLinkError.invalidHandshake
            }
            return request
        }

        package func stageRotation(
            _ certificates: ClusterWorkerEnrollmentCertificates, rotationUUID: UUID, timeout: Duration,
            recorder: (any ControlSecurityAuditRecording)? = nil
        ) async throws {
            guard case .staged(let id) = try await rotation(.stage(rotationUUID, certificates), timeout: timeout, recorder: recorder),
                  id == rotationUUID else { throw ClusterEnrolledLinkError.invalidHandshake }
        }

        private func rotation(
            _ action: ClusterWorkerRotationWire.Action, timeout: Duration, recorder: (any ControlSecurityAuditRecording)?
        ) async throws -> ClusterWorkerRotationWire.Outcome {
            guard let node = UUID(uuidString: worker.identity.nodeID.rawValue) else { throw ClusterEnrolledLinkError.unauthorizedPeer }
            let audit = recorder.map { ClusterExecutionWireAudit(recorder: $0, subject: controlNodeID.rawValue, side: .control) }
            return try await withQUICTimeout(timeout) {
                try requireUnfenced()
                return try await ClusterWorkerRotationWire.send(action, linkOperationUUID: clusterOperationUUID, worker: node, audit: audit) {
                    try await openOperationStream(.workerRotation, operation: $0, priority: .control, authorize: {})
                }
            }
        }

        package func removeWorker(
            _ intent: ClusterWorkerRemovalIntent, timeout: Duration, runReferences: [ClusterRunRemovalProof.Reference] = [],
            commitRunProof: (@Sendable (ClusterRunRemovalProof, String) throws -> Void)? = nil,
            recorder: (any ControlSecurityAuditRecording)? = nil
        ) async throws {
            fence()
            defer { cancel() }
            try intent.validate()
            guard let previousEpoch = UInt64(exactly: intent.previousEpoch), membershipEpoch.value <= previousEpoch,
                  controlNodeID == ClusterNodeID(uuid: intent.controlNodeUUID),
                  worker.identity.nodeID == ClusterNodeID(uuid: intent.workerUUID),
                  worker.identity.clusterID == ClusterID(uuid: intent.clusterUUID),
                  worker.identity.generation.value == UInt64(exactly: intent.authorityGeneration),
                  worker.authorityCertificateSHA256 == intent.authoritySHA256,
                  worker.certificateSHA256 == intent.activeLeaves?.serverSHA256
                    || worker.certificateSHA256 == intent.rotation?.leaves.serverSHA256 else {
                throw ClusterEnrolledLinkError.unauthorizedPeer
            }
            try await withQUICTimeout(timeout) {
                if let commitRunProof {
                    try await ClusterWorkerRemovalWire.deliverRunProof(intent, references: runReferences,
                        linkOperationUUID: clusterOperationUUID, recorder: recorder,
                        open: { try await openRemovalStream(.runRemovalProof, operation: intent.id) },
                        commit: { try commitRunProof($0, worker.certificateSHA256) })
                } else {
                    try await ClusterWorkerRemovalWire.deliver(intent, linkOperationUUID: clusterOperationUUID, recorder: recorder) {
                        try await openRemovalStream(.workerRemoval, operation: intent.id)
                    }
                }
            }
        }

        package func fence() {
            admission.state.withLock { state in
                guard !state.fenced else { return }
                state.fenced = true
                state.serviceRelay?.cancel()
                state.serviceRelay = nil
                link.cancelCurrentStreams()
            }
        }

        package func cancel() {
            fence()
            link.cancel()
        }

        package func requireUnfenced() throws {
            guard admission.state.withLock({ !$0.fenced }) else { throw ClusterEnrolledLinkError.unauthorizedPeer }
        }

        private func openRemovalStream(_ selector: ClusterOperationSelector, operation: UUID) async throws -> ClusterOperationSelector.Opened {
            while true {
                do {
                    return try await link.openOperationStream(selector, operation: operation, priority: .control) { try Task.checkCancellation() }
                } catch ClusterQUICLinkError.streamLimit {
                    // Closed streams return their native QUIC credit asynchronously.
                    try await Task.sleep(for: .milliseconds(20))
                }
            }
        }
    }

    package typealias ReplicaLogsHandler = @Sendable (
        ClusterWorkerReplicaLogsQuery, ClusterSessionHandoff, @escaping @Sendable () throws -> Void
    ) async throws -> ClusterReplicaLogRead

    package typealias ReplicaExecHandler = @Sendable (
        ClusterWorkerReplicaExecQuery, ClusterSessionHandoff, @escaping @Sendable () throws -> Void
    ) async throws -> RuntimeReplicaExecResult

    package static let capacityHeaderBytes = 17
    private static let capacityRequest = Data([2])
    private static let versionedCapacityRequest = Data([6])
    private static let tracedCapacityRequest = Data([7])
    static let maximumReportBytes = capacityHeaderBytes + ClusterNodeCapacityReport.maximumEncodedBytes

    package static func capacityHeader(_ operationUUID: UUID) -> Data {
        withUnsafeBytes(of: operationUUID.uuid) { tracedCapacityRequest + Data($0) }
    }

    static func decodeCapacity(_ bytes: Data) throws -> ClusterNodeCapacityReport {
        guard (1...ClusterNodeCapacityReport.maximumEncodedBytes).contains(bytes.count) else { throw ClusterEnrolledLinkError.invalidHandshake }
        let capacity = try JSONDecoder().decode(ClusterNodeCapacityReport.self, from: bytes)
        guard try ControlPlaneCanonicalJSON.encode(capacity) == bytes else { throw ClusterEnrolledLinkError.unauthorizedPeer }
        return capacity
    }

    package static func establishControl(
        on link: ClusterQUICLink, controlIdentity: ClusterNodeAgentTransportIdentity,
        membershipEpoch: ClusterMembershipEpoch, timeout: Duration
    ) async throws -> ControlSession {
        do {
            guard case .server(let worker) = link.authenticatedPeer else {
                throw ClusterEnrolledLinkError.unauthorizedPeer
            }
            let operationUUID = try await ClusterEnrolledLinkHandshake.authenticateEnrolledSession(
                on: link, identity: controlIdentity, membershipEpoch: membershipEpoch, purpose: .heartbeat, timeout: timeout
            )
            link.beginApplicationMeasurements()
            return ControlSession(worker: worker, clusterOperationUUID: operationUUID,
                                  controlNodeID: controlIdentity.certificateIdentity.nodeID, membershipEpoch: membershipEpoch, link: link)
        } catch {
            link.cancel()
            throw error
        }
    }

    package static func deliverRevokedRemoval(
        _ intent: ClusterWorkerRemovalIntent, on link: ClusterQUICLink,
        controlIdentity: ClusterNodeAgentTransportIdentity, timeout: Duration, runReferences: [ClusterRunRemovalProof.Reference] = [],
        commitRunProof: (@Sendable (ClusterRunRemovalProof, String) throws -> Void)? = nil,
        recorder: (any ControlSecurityAuditRecording)? = nil
    ) async throws {
        defer { link.cancel() }
        try intent.validate()
        guard let epoch = UInt64(exactly: intent.previousEpoch), case .server(let worker) = link.authenticatedPeer else {
            throw ClusterEnrolledLinkError.unauthorizedPeer
        }
        let membershipEpoch = ClusterMembershipEpoch(epoch)
        try await withQUICTimeout(timeout) {
            let operationUUID = try await ClusterEnrolledLinkHandshake.authenticateEnrolledSession(
                on: link, identity: controlIdentity, membershipEpoch: membershipEpoch, purpose: .removal, timeout: timeout
            )
            let session = ControlSession(worker: worker, clusterOperationUUID: operationUUID,
                                         controlNodeID: controlIdentity.certificateIdentity.nodeID, membershipEpoch: membershipEpoch, link: link)
            try await session.removeWorker(intent, timeout: timeout, runReferences: runReferences,
                                           commitRunProof: commitRunProof, recorder: recorder)
        }
    }

    package static func confirmRotation(
        _ rotationUUID: UUID, on link: ClusterQUICLink, controlIdentity: ClusterNodeAgentTransportIdentity,
        membershipEpoch: ClusterMembershipEpoch, timeout: Duration, recorder: (any ControlSecurityAuditRecording)? = nil,
        publish: @escaping @Sendable (ClusterCertificatePeer) throws -> Void
    ) async throws {
        defer { link.cancel() }
        guard case .server(let worker) = link.authenticatedPeer, let node = UUID(uuidString: worker.identity.nodeID.rawValue) else {
            throw ClusterEnrolledLinkError.unauthorizedPeer
        }
        let audit = recorder.map {
            ClusterExecutionWireAudit(recorder: $0, subject: controlIdentity.certificateIdentity.nodeID.rawValue, side: .control)
        }
        try await withQUICTimeout(timeout) {
            let linkOperationUUID = try await ClusterEnrolledLinkHandshake.authenticateEnrolledSession(
                on: link, identity: controlIdentity, membershipEpoch: membershipEpoch, purpose: .rotation, timeout: timeout
            )
            try Task.checkCancellation()
            try publish(worker)
            guard case .confirmed(let id) = try await ClusterWorkerRotationWire.send(
                .confirm(rotationUUID), linkOperationUUID: linkOperationUUID, worker: node, audit: audit, open: {
                    try await link.openOperationStream(.workerRotation, operation: $0, priority: .control) { try Task.checkCancellation() }
                }), id == rotationUUID else { throw ClusterEnrolledLinkError.invalidHandshake }
        }
    }

    package struct WorkerRotation: Sendable {
        let service: ClusterWorkerCertificateRotation
        let localWorker: UUID
        let localMembershipEpoch: Int64
        let localServerSHA256: String
        let proofOnly: Bool

        package init(service: ClusterWorkerCertificateRotation, localWorker: UUID, localMembershipEpoch: Int64,
                     localServerSHA256: String, proofOnly: Bool) {
            self.service = service
            self.localWorker = localWorker
            self.localMembershipEpoch = localMembershipEpoch
            self.localServerSHA256 = localServerSHA256
            self.proofOnly = proofOnly
        }
    }

    package static func serve(
        on link: ClusterQUICLink, timeout: Duration,
        authorityForEpoch: @escaping @Sendable (ClusterMembershipEpoch) throws -> ClusterSessionAuthority,
        sample: @escaping @Sendable () async throws -> ClusterNodeCapacityReport,
        removal: ClusterWorkerRemovalHandler? = nil, rotation: WorkerRotation? = nil, removalOnly: Bool = false,
        restoreInventoryAuthority: (@Sendable (ClusterMembershipEpoch) throws -> ClusterSessionAuthority)? = nil,
        restoreInventory: (@Sendable (Data, ClusterLinkWorkerSession) async throws -> Data)? = nil,
        planSlice: (@Sendable (ClusterWorkerPlanSliceRequest, ClusterSessionHandoff) async throws -> String)? = nil,
        planRollingUpdate: (@Sendable (ClusterWorkerRollingUpdatePlanRequest, ClusterSessionHandoff) async throws -> ClusterWorkerRollingUpdatePlan)? = nil,
        prepareRollingUpdate: (@Sendable (
            ClusterWorkerRollingUpdatePrepareRequest, ClusterSessionHandoff, @escaping @Sendable () throws -> Void
        ) async throws -> ClusterWorkerRollingUpdatePlan)? = nil,
        executeRollingUpdate: (@Sendable (
            ClusterWorkerRollingUpdateExecuteRequest, ClusterSessionHandoff, @escaping @Sendable () throws -> Void
        ) async throws -> ClusterWorkerRollingUpdateExecuteResult)? = nil,
        executeSlice: (@Sendable (
            ClusterWorkerPlanSliceRequest, String, ClusterSessionHandoff, @escaping @Sendable () throws -> Void
        ) async throws -> ClusterWorkerExecuteSliceResult)? = nil,
        executeRun: (@Sendable (
            ClusterWorkerRunRequest, ClusterSessionHandoff, @escaping @Sendable () throws -> Void
        ) async throws -> ClusterWorkerRunJournal.Receipt?)? = nil,
        previewRun: (@Sendable (
            ClusterWorkerRunPreviewRequest, ClusterSessionHandoff, @escaping @Sendable () throws -> Void
        ) async throws -> String)? = nil,
        deliverReadiness: (@Sendable (ClusterWorkerReadinessDelivery, ClusterSessionHandoff) async throws -> Void)? = nil,
        collectReadiness: (@Sendable (ClusterWorkerReadinessCollection, ClusterSessionHandoff) async throws -> [ClusterDependencyFact])? = nil,
        observeReplicas: (@Sendable (ClusterWorkerReadinessCollection, ClusterSessionHandoff) async throws -> [ClusterReplicaObservation])? = nil,
        readReplicaLogs: ReplicaLogsHandler? = nil,
        executeReplica: ReplicaExecHandler? = nil,
        collectEvents: (@Sendable (ClusterWorkerEventsQuery, ClusterSessionHandoff, UUID) async throws -> ClusterWorkerEventsReply)? = nil,
        acceptedGeneration: (@Sendable (ClusterWorkerGenerationRequest, ClusterSessionHandoff) async throws -> ClusterWorkerAcceptedGeneration?)? = nil,
        prepareImage: (@Sendable (ClusterWorkerImagePullRequest, ClusterSessionHandoff, @escaping @Sendable () throws -> Void)
            async throws -> RuntimeImageDigestLock)? = nil,
        stageSecrets: SecretStageHandler? = nil, authorizeSecretInstall: SecretInstallAuthorizer? = nil,
        serviceStream: ServiceHandler? = nil, gatewayReadiness: GatewayReadinessHandler? = nil,
        registerWorkerRelay: WorkerRelayRegistration? = nil,
        executionAuditRecorder: (any ControlSecurityAuditRecording)? = nil,
        onOrdinaryLinkState: (@Sendable (LinkState, UUID) -> Void)? = nil
    ) async throws {
        do {
            let (session, purpose) = try await ClusterEnrolledLinkHandshake.acceptEnrolledSession(
                on: link, timeout: timeout, authorityForEpoch: authorityForEpoch,
                restoreInventoryAuthority: restoreInventoryAuthority,
                authorizePurpose: { purpose in
                    if removalOnly, purpose != .removal { throw ClusterEnrolledLinkError.unauthorizedPeer }
                    switch purpose {
                    case .heartbeat where rotation?.proofOnly == true, .rotation where rotation == nil:
                        throw ClusterEnrolledLinkError.unauthorizedPeer
                    case .restoreInventory where restoreInventory == nil || rotation?.proofOnly == true:
                        throw ClusterEnrolledLinkError.unauthorizedPeer
                    default: break
                    }
                }
            )
            let unregister = purpose == .heartbeat ? try await registerRelay(registerWorkerRelay, link: link, session: session) : nil
            defer { unregister?() }
            let recordLinkState = purpose == .heartbeat ? onOrdinaryLinkState : nil
            let operationUUID = recordLinkState == nil ? nil : await session.authenticatedOperationUUID
            if let operationUUID { recordLinkState?(.connected, operationUUID) }
            defer { if let operationUUID { recordLinkState?(.disconnected, operationUUID) } }
            await withDiscardingTaskGroup { streams in
                for await stream in link.inboundStreams {
                    streams.addTask {
                        defer { stream.cancel() }
                        do {
                            let marker = try await withQUICTimeout(timeout) {
                                try await stream.receiveFrame(maximumPayloadBytes: capacityHeaderBytes)
                            }
                            if link.tracesHandshake {
                                guard let marker, marker.count == capacityHeaderBytes,
                                      ClusterWorkerEventsWire.format(for: marker) != .streamTrace else {
                                    throw ClusterEnrolledLinkError.invalidHandshake
                                }
                            }
                            if let marker, ClusterWorkerServiceStreamWire.selector.matches(marker) {
                                guard purpose == .heartbeat, let serviceStream else { throw ClusterEnrolledLinkError.invalidHandshake }
                                try await ClusterWorkerServiceStreamWire.serve(
                                    on: stream, selector: marker, link: link, session: session, timeout: timeout, recorder: executionAuditRecorder, handler: serviceStream
                                )
                                return
                            }
                            if let marker, ClusterWorkerSecretStageWire.selector.matches(marker) {
                                guard purpose == .heartbeat, let stageSecrets else { throw ClusterEnrolledLinkError.invalidHandshake }
                                try await withQUICTimeout(.seconds(30)) {
                                    try await ClusterWorkerSecretStageWire.serve(on: stream, selectorHeader: marker, link: link, session: session, recorder: executionAuditRecorder, handler: stageSecrets)
                                }
                                return
                            }
                            if let marker, ClusterWorkerSecretValueWire.selector.matches(marker) {
                                guard purpose == .heartbeat, let authorizeSecretInstall else { throw ClusterEnrolledLinkError.invalidHandshake }
                                try await withQUICTimeout(.seconds(30)) {
                                    try await ClusterWorkerSecretValueWire.serve(on: stream, selectorHeader: marker, link: link, session: session, recorder: executionAuditRecorder, authorize: authorizeSecretInstall)
                                }
                                return
                            }
                            if let marker, ClusterWorkerReplicaExecWire.selector.matches(marker) {
                                guard purpose == .heartbeat, let executeReplica else { throw ClusterEnrolledLinkError.unauthorizedPeer }
                                try await withQUICTimeout(ClusterWorkerReplicaExecWire.timeout) {
                                    try await ClusterWorkerReplicaExecWire.serve(on: stream, header: marker, link: link, session: session, handler: executeReplica)
                                }
                                return
                            }
                            let deadline: Duration = switch marker {
                            case let header? where ClusterWorkerExecuteSliceWire.selector.matches(header) || ClusterWorkerRollingUpdateExecuteWire.selector.matches(header):
                                .seconds(300)
                            case let header? where ClusterWorkerRunWire.selector.matches(header): ClusterWorkerRunWire.timeout
                            case let header? where ClusterOperationSelector.runRemovalProof.matches(header): ClusterWorkerRemovalWire.runProofTimeout
                            case let header? where ClusterWorkerReadinessCollectionWire.selector.matches(header): .seconds(40)
                            case let selector? where ClusterWorkerImagePullWire.selector.matches(selector): ClusterWorkerImagePullRequest.timeout
                            case let header? where ClusterWorkerReplicaLogsWire.selector.matches(header): .seconds(15)
                            default: timeout
                            }
                            try await withQUICTimeout(deadline) {
                                try await serveRequest(
                                    on: stream, marker: marker, link: link, session: session, purpose: purpose, sample: sample,
                                    removal: removal, rotation: rotation, planSlice: planSlice, planRollingUpdate: planRollingUpdate,
                                    prepareRollingUpdate: prepareRollingUpdate, executeRollingUpdate: executeRollingUpdate,
                                    executeSlice: executeSlice, executeRun: executeRun, previewRun: previewRun,
                                    deliverReadiness: deliverReadiness, collectReadiness: collectReadiness,
                                    observeReplicas: observeReplicas, readReplicaLogs: readReplicaLogs,
                                    collectEvents: collectEvents, acceptedGeneration: acceptedGeneration,
                                    prepareImage: prepareImage, gatewayReadiness: gatewayReadiness, executionAuditRecorder: executionAuditRecorder,
                                    restoreInventory: restoreInventory, recordLinkState: recordLinkState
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
        planRollingUpdate: ClusterWorkerRollingUpdatePlanWire.Handler?,
        prepareRollingUpdate: ClusterWorkerRollingUpdatePlanWire.PrepareHandler?,
        executeRollingUpdate: ClusterWorkerRollingUpdateExecuteWire.Handler?,
        executeSlice: ClusterWorkerExecuteSliceWire.Handler?, executeRun: ClusterWorkerRunWire.Handler?,
        previewRun: ClusterWorkerRunPreviewWire.Handler?,
        deliverReadiness: ClusterWorkerReadinessWire.Handler?,
        collectReadiness: ClusterWorkerReadinessCollectionWire.Handler?, observeReplicas: ClusterWorkerReplicaObservationWire.Handler?,
        readReplicaLogs: ReplicaLogsHandler?, collectEvents: ClusterWorkerEventsWire.Handler?,
        acceptedGeneration: ClusterWorkerGenerationWire.Handler?,
        prepareImage: ClusterWorkerImagePullWire.Handler?, gatewayReadiness: GatewayReadinessHandler?,
        executionAuditRecorder: (any ControlSecurityAuditRecording)?,
        restoreInventory: (@Sendable (Data, ClusterLinkWorkerSession) async throws -> Data)?,
        recordLinkState: (@Sendable (LinkState, UUID) -> Void)?
    ) async throws {
        if purpose == .restoreInventory {
            guard let marker, let restoreInventory else {
                throw ClusterEnrolledLinkError.unauthorizedPeer
            }
            try await serveRestoreInventory(on: stream, selector: marker, session: session, handler: restoreInventory)
            return
        }
        switch marker {
        case let request? where purpose == .heartbeat && [capacityRequest, versionedCapacityRequest].contains(request):
            try await serveReport(on: stream, session: session, versioned: request == versionedCapacityRequest,
                                  sample: sample, recordLinkState: recordLinkState)
        case let header? where ClusterOperationSelector.planSlice.matches(header) || ClusterOperationSelector.planOffer.matches(header):
            guard purpose == .heartbeat, let planSlice else { throw ClusterEnrolledLinkError.invalidHandshake }
            try await ClusterWorkerPlanSliceWire.serve(
                on: stream, header: header, link: link, session: session,
                recorder: executionAuditRecorder, planner: planSlice
            )
        case let header? where purpose == .heartbeat && ClusterOperationSelector.rolloutPlan.matches(header):
            guard let planRollingUpdate else { throw ClusterEnrolledLinkError.invalidHandshake }
            try await ClusterWorkerRollingUpdatePlanWire.serve(
                on: stream, header: header, link: link, session: session, recorder: executionAuditRecorder, handler: planRollingUpdate
            )
        case let header? where purpose == .heartbeat && ClusterOperationSelector.rolloutPreparation.matches(header):
            guard let prepareRollingUpdate else { throw ClusterEnrolledLinkError.invalidHandshake }
            try await ClusterWorkerRollingUpdatePlanWire.servePreparation(
                on: stream, header: header, link: link, session: session, recorder: executionAuditRecorder, handler: prepareRollingUpdate
            )
        case let header? where purpose == .heartbeat && ClusterWorkerRollingUpdateExecuteWire.selector.matches(header):
            guard let executeRollingUpdate else { throw ClusterEnrolledLinkError.invalidHandshake }
            try await ClusterWorkerRollingUpdateExecuteWire.serve(
                on: stream, header: header, link: link, session: session, recorder: executionAuditRecorder, handler: executeRollingUpdate
            )
        case let header? where purpose == .heartbeat && ClusterWorkerExecuteSliceWire.selector.matches(header):
            guard let executeSlice else { throw ClusterEnrolledLinkError.invalidHandshake }
            try await ClusterWorkerExecuteSliceWire.serve(
                on: stream, header: header, link: link, session: session, recorder: executionAuditRecorder, handler: executeSlice
            )
        case let header? where purpose == .heartbeat && ClusterWorkerRunWire.selector.matches(header):
            guard let executeRun else { throw ClusterEnrolledLinkError.invalidHandshake }
            try await ClusterWorkerRunWire.serve(
                on: stream, header: header, link: link, session: session, recorder: executionAuditRecorder, handler: executeRun
            )
        case let header? where purpose == .heartbeat && ClusterWorkerRunPreviewWire.selector.matches(header):
            guard let previewRun else { throw ClusterEnrolledLinkError.invalidHandshake }
            try await ClusterWorkerRunPreviewWire.serve(on: stream, header: header, link: link, session: session,
                                                       recorder: executionAuditRecorder, handler: previewRun)
        case let header? where purpose == .heartbeat && ClusterWorkerReadinessWire.selector.matches(header):
            guard let deliverReadiness else { throw ClusterEnrolledLinkError.invalidHandshake }
            try await ClusterWorkerReadinessWire.serve(
                on: stream, header: header, link: link, session: session, recorder: executionAuditRecorder, handler: deliverReadiness
            )
        case let header? where purpose == .heartbeat && ClusterWorkerReadinessCollectionWire.selector.matches(header):
            guard let collectReadiness else { throw ClusterEnrolledLinkError.invalidHandshake }
            try await ClusterWorkerReadinessCollectionWire.serve(
                on: stream, header: header, link: link, session: session, recorder: executionAuditRecorder, handler: collectReadiness
            )
        case let header? where purpose == .heartbeat && ClusterWorkerReplicaObservationWire.selector.matches(header):
            guard let observeReplicas else { throw ClusterEnrolledLinkError.invalidHandshake }
            try await ClusterWorkerReplicaObservationWire.serve(
                on: stream, header: header, link: link, session: session, recorder: executionAuditRecorder, handler: observeReplicas
            )
        case let header? where purpose == .heartbeat && ClusterWorkerReplicaLogsWire.selector.matches(header):
            guard let readReplicaLogs else { throw ClusterEnrolledLinkError.invalidHandshake }
            try await ClusterWorkerReplicaLogsWire.serve(on: stream, header: header, link: link, session: session, handler: readReplicaLogs)
        case let request? where purpose == .heartbeat && ClusterWorkerEventsWire.format(for: request) != nil:
            guard let collectEvents else { throw ClusterEnrolledLinkError.invalidHandshake }
            try await ClusterWorkerEventsWire.serve(on: stream, marker: request, session: session, handler: collectEvents)
        case let header? where purpose == .heartbeat && ClusterWorkerGenerationWire.selector.matches(header):
            guard let acceptedGeneration else { throw ClusterEnrolledLinkError.invalidHandshake }
            try await ClusterWorkerGenerationWire.serve(
                on: stream, header: header, link: link, session: session, recorder: executionAuditRecorder, handler: acceptedGeneration
            )
        case let header? where purpose == .heartbeat && ClusterGatewayReadinessWire.selector.matches(header):
            guard let gatewayReadiness else { throw ClusterEnrolledLinkError.invalidHandshake }
            try await ClusterGatewayReadinessWire.serve(on: stream, header: header, link: link, session: session,
                recorder: executionAuditRecorder, handler: gatewayReadiness)
        case let selector? where purpose == .heartbeat && ClusterWorkerImagePullWire.selector.matches(selector):
            guard let prepareImage else { throw ClusterEnrolledLinkError.invalidHandshake }
            try await ClusterWorkerImagePullWire.serve(on: stream, selector: selector, link: link, session: session, handler: prepareImage)
        case let header? where ClusterWorkerRotationWire.selector.matches(header):
            guard let rotation else { throw ClusterEnrolledLinkError.invalidHandshake }
            try await ClusterWorkerRotationWire.serve(
                on: stream, header: header, session: session, purpose: purpose, rotation: rotation.service,
                localWorker: rotation.localWorker, localMembershipEpoch: rotation.localMembershipEpoch,
                localServerSHA256: rotation.localServerSHA256, recorder: executionAuditRecorder
            )
        case let header? where purpose == .removal && ClusterOperationSelector.runRemovalProof.matches(header):
            guard let removal else { throw ClusterEnrolledLinkError.invalidHandshake }
            try await ClusterWorkerRemovalWire.receive(on: stream, header: header, link: link, session: session,
                                                        recorder: executionAuditRecorder, handler: removal, transferRunProof: true)
        case let header? where purpose != .rotation && ClusterOperationSelector.workerRemoval.matches(header):
            guard let removal else { throw ClusterEnrolledLinkError.invalidHandshake }
            try await ClusterWorkerRemovalWire.receive(on: stream, header: header, link: link, session: session,
                                                        recorder: executionAuditRecorder, handler: removal)
        case let request? where request.first == tracedCapacityRequest.first && purpose == .heartbeat:
            guard let operationUUID = await session.authenticatedOperationUUID,
                  request == capacityHeader(operationUUID) else { throw ClusterEnrolledLinkError.invalidHandshake }
            try await serveReport(on: stream, session: session, versioned: true, header: request,
                                  sample: sample, recordLinkState: recordLinkState)
        default:
            throw ClusterEnrolledLinkError.invalidHandshake
        }
    }
}
