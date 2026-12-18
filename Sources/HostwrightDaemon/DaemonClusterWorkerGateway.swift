import Foundation
import HostwrightCluster
import HostwrightControlPlane
import HostwrightCore
import HostwrightManifest
import HostwrightNetworkHelperCore
import HostwrightReconciler
import HostwrightState
import Synchronization

final class DaemonClusterWorkerGateway: Sendable {
    private struct Peer: Sendable {
        let id = UUID()
        let link: ClusterQUICLink
        let authorize: @Sendable () throws -> Void
    }

    private struct ReadyPlacements: Sendable {
        let binding: ClusterAssignmentBinding
        let placementIDs: Set<UUID>
        let expiresAt: ContinuousClock.Instant
    }

    private struct State {
        var peer: Peer?
        var latestSequence: UInt64 = 0
        var readiness: [UUID: ReadyPlacements] = [:]
    }

    let store: SQLiteStateStore
    private let state = Mutex(State())
    private let auditRecorder: (any ControlSecurityAuditRecording)?

    init(store: SQLiteStateStore, auditRecorder: (any ControlSecurityAuditRecording)? = nil) {
        self.store = store
        self.auditRecorder = auditRecorder
    }

    func register(
        _ link: ClusterQUICLink, authorize: @escaping @Sendable () throws -> Void
    ) -> @Sendable () -> Void {
        let peer = Peer(link: link, authorize: authorize)
        state.withLock { $0 = State(peer: peer) }
        return {
            self.state.withLock {
                if $0.peer?.id == peer.id { $0 = State() }
            }
        }
    }

    func run() async {
        guard let installation = store.configuration.localPathResolution, let executable = Bundle.main.executableURL else { return }
        while !Task.isCancelled {
            do {
                try await DaemonClusterGatewaySockets.run(installation: installation, executable: executable) { target in
                    try self.requireReadyRoute(target)
                } forward: { socket in
                    try await self.forward(socket)
                }
            } catch is CancellationError {
                return
            } catch {
                do { try await Task.sleep(for: .seconds(2)) }
                catch { return }
            }
        }
    }

    func updateReadiness(
        _ update: ClusterGatewayReadinessUpdate, on link: ClusterQUICLink, authorize: @Sendable () throws -> Void
    ) throws {
        try authorize()
        let project = update.binding.projectUUID
        let journal = ClusterWorkerAssignmentJournal(store: store)
        guard let assignment = try journal.current(project: project),
              assignment.binding == update.binding, assignment.clusterOperationUUID == update.operationUUID,
              assignment.nodeUUID == update.targetNodeUUID else { throw ClusterEnrolledLinkError.unauthorizedPeer }
        let manifest = try ManifestValidator.validated(assignment.inputs.canonicalManifest)
        let placement = try ClusterSupersededStopPlan.placementMap(assignment.inputs, project: project)
        let services = ClusterGatewayPlacementValidation.readinessServices(in: manifest)
        let eligible = Set(placement.replicas.filter {
            $0.nodeUUID != assignment.nodeUUID && services.contains($0.serviceName)
        }.compactMap { UUID(uuidString: $0.placementID(projectUUID: project)) })
        let ready = Set(update.placements)
        guard ready.isSubset(of: eligible), ready.count == update.placements.count,
              (1...ClusterDependencyFactRepository.maximumReadyAgeMilliseconds).contains(update.validForMilliseconds) else {
            throw ClusterEnrolledLinkError.unauthorizedPeer
        }
        try authorize()
        try state.withLock { state in
            guard state.peer?.link === link, state.latestSequence < update.sequence else {
                throw ClusterEnrolledLinkError.unauthorizedPeer
            }
            let now = ContinuousClock.now
            state.readiness = state.readiness.filter { $0.value.expiresAt > now }
            if ready.isEmpty {
                state.readiness[project] = nil
            } else {
                guard state.readiness[project] != nil || state.readiness.count < 512 else {
                    throw ClusterEnrolledLinkError.unauthorizedPeer
                }
                state.readiness[project] = .init(binding: assignment.binding, placementIDs: ready,
                    expiresAt: now + .milliseconds(update.validForMilliseconds))
            }
            state.latestSequence = update.sequence
        }
    }

    func readyPlacements(for binding: ClusterAssignmentBinding) -> Set<UUID> {
        guard let (peer, placements) = currentReadiness(for: binding, at: .now), (try? peer.authorize()) != nil else { return [] }
        return placements
    }

    private func currentReadiness(for binding: ClusterAssignmentBinding, at now: ContinuousClock.Instant) -> (Peer, Set<UUID>)? {
        state.withLock {
            guard let peer = $0.peer, let ready = $0.readiness[binding.projectUUID], ready.binding == binding,
                  ready.expiresAt > now else { return nil }
            return (peer, ready.placementIDs)
        }
    }

    func requireReadyRoute(_ target: NetworkHelperSocketHandoffTarget, at now: ContinuousClock.Instant = .now) throws {
        _ = try readyRoute(target, at: now)
    }

    private func readyRoute(
        _ target: NetworkHelperSocketHandoffTarget, at now: ContinuousClock.Instant
    ) throws -> ([UUID], ClusterAcceptedAssignment, Peer) {
        let assignment = try requireScope(target)
        guard let (peer, placements) = currentReadiness(for: assignment.binding, at: now) else {
            throw ClusterEnrolledLinkError.unauthorizedPeer
        }
        try peer.authorize()
        return (try destinations(for: target, assignment: assignment, ready: placements), assignment, peer)
    }

    func route(_ target: NetworkHelperSocketHandoffTarget) throws -> (ClusterServiceRelayWire.Request, ClusterAcceptedAssignment) {
        let assignment = try requireScope(target)
        let replicas = try destinations(for: target, assignment: assignment, ready: nil)
        guard let destination = replicas.first else { throw ClusterEnrolledLinkError.unauthorizedPeer }
        return (request(for: target, assignment: assignment, destination: destination, id: target.requestUUID), assignment)
    }

    private func destinations(
        for target: NetworkHelperSocketHandoffTarget, assignment: ClusterAcceptedAssignment, ready: Set<UUID>?
    ) throws -> [UUID] {
        let manifest = try ManifestValidator.validated(assignment.inputs.canonicalManifest)
        let placement = try ClusterSupersededStopPlan.placementMap(assignment.inputs, project: target.projectUUID)
        guard let service = manifest.services.first(where: { $0.name == target.serviceName }),
              service.publishedPorts.contains(where: {
                  $0.protocolName == .tcp && $0.containerPortRange.contains(Int(target.port))
              }) else {
            throw ClusterEnrolledLinkError.unauthorizedPeer
        }
        let replicas = placement.replicas.filter {
            $0.nodeUUID == target.nodeUUID && $0.serviceName == target.serviceName
        }.sorted { $0.replicaIndex < $1.replicaIndex }.compactMap { replica -> UUID? in
            guard let id = UUID(uuidString: replica.placementID(projectUUID: placement.projectUUID)),
                  ready?.contains(id) ?? true else { return nil }
            return id
        }
        guard !replicas.isEmpty else { throw ClusterEnrolledLinkError.unauthorizedPeer }
        return DaemonClusterGatewaySockets.ingressOrder(replicas, for: target)
    }

    private func request(
        for target: NetworkHelperSocketHandoffTarget, assignment: ClusterAcceptedAssignment, destination: UUID, id: UUID
    ) -> ClusterServiceRelayWire.Request {
        .init(
            requestUUID: id, projectUUID: target.projectUUID, operationUUID: assignment.clusterOperationUUID,
            sourceAssignmentUUID: assignment.binding.assignmentUUID, destinationNodeUUID: target.nodeUUID,
            placementID: destination, service: target.serviceName, port: target.port, release: HostwrightIdentity.version
        )
    }

    private func requireScope(_ target: NetworkHelperSocketHandoffTarget) throws -> ClusterAcceptedAssignment {
        try Task.checkCancellation()
        let project = target.projectUUID
        guard let assignment = try ClusterWorkerAssignmentJournal(store: store).current(project: project),
              assignment.binding.assignmentUUID == target.assignmentUUID, assignment.nodeUUID != target.nodeUUID else {
            throw ClusterEnrolledLinkError.unauthorizedPeer
        }
        switch target.socketKind {
        case .gatewayTCP:
            guard let scope = target.gateway, let dns = try DaemonClusterGatewaySockets.activeDNS(
                project: project, id: scope.dnsUUID, generation: scope.generation, fence: scope.fencingToken, store: store
            ), try DaemonClusterGatewaySockets.hasActiveReservation(for: target, scope: scope, dns: dns, store: store) else {
                throw ClusterEnrolledLinkError.unauthorizedPeer
            }
        case .ingressUpstream:
            guard let scope = target.ingress, try DaemonClusterGatewaySockets.activeDNS(
                project: project, id: scope.dnsUUID, generation: scope.generation, fence: scope.fencingToken, store: store
            ) != nil else { throw ClusterEnrolledLinkError.unauthorizedPeer }
            let manifest = try ManifestValidator.validated(assignment.inputs.canonicalManifest)
            guard DaemonClusterGatewaySockets.permitsIngressRoute(target, scope: scope, manifest: manifest) else {
                throw ClusterEnrolledLinkError.unauthorizedPeer
            }
        }
        return assignment
    }

    func forward(_ socket: NetworkHelperReceivedSocket) async throws {
        let target = socket.target
        let (replicas, assignment, peer) = try readyRoute(target, at: .now)
        let isIngress = target.socketKind == .ingressUpstream
        let candidates = isIngress ? replicas[...] : replicas.prefix(1)
        let timeout = isIngress ? try NetworkHelperSocketHandoff.connectionBudget(for: target) : .seconds(20)
        let deadline = ContinuousClock.now + timeout
        let authorize: @Sendable () throws -> Void = {
            try peer.authorize()
            guard self.state.withLock({ $0.peer?.id }) == peer.id,
                  try self.requireScope(target) == assignment else {
                throw ClusterEnrolledLinkError.unauthorizedPeer
            }
        }
        let audit = auditRecorder.map {
            ClusterExecutionWireAudit(recorder: $0, subject: assignment.nodeUUID.uuidString.lowercased(), side: .worker)
        }
        var lastError: any Error = NetworkHelperSocketHandoffError.timedOut
        for (index, placement) in candidates.enumerated() {
            try authorize()
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { break }
            let request = request(for: target, assignment: assignment, destination: placement, id: index == 0 ? target.requestUUID : UUID())
            let requireReady: @Sendable () throws -> Void = {
                try authorize()
                guard let (current, placements) = self.currentReadiness(for: assignment.binding, at: .now),
                      current.id == peer.id, placements.contains(placement) else { throw ClusterEnrolledLinkError.unauthorizedPeer }
            }
            let opened: DaemonClusterServiceRelay.Opened
            do {
                opened = try await DaemonClusterServiceRelay.open(request, on: peer.link, audit: audit,
                    timeout: remaining / (candidates.count - index), authorize: requireReady)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                continue
            }
            defer { opened.stream.cancel() }
            try await socket.withDescriptor { descriptor in
                let local = try DaemonClusterServiceSocket.duplicateAcceptedSocket(descriptor)
                try await store.events.withServiceTunnel(operationUUID: opened.operationUUID, nodeUUID: request.destinationNodeUUID) {
                    try requireReady()
                    try socket.confirmIngressConnection()
                    try await local.forward(stream: opened.stream, revalidate: authorize)
                }
            }
            return
        }
        throw lastError
    }
}

#if HOSTWRIGHT_TEST_RUNTIME
extension DaemonClusterWorkerGateway {
    /// A private VM listener has no native DNS reservation. Require the verified local Up
    /// receipt and the control's live readiness grant for the pinned remote service.
    func recordingRoute(_ entry: RecordingGateway.Entry) throws -> RecordingGateway.Route {
        let journal = ClusterWorkerAssignmentJournal(store: store)
        guard let assignment = try journal.current(project: entry.projectUUID),
              let (peer, placements) = currentReadiness(for: assignment.binding, at: .now),
              let group = try store.operationGroups.latest(groupIdempotencyKey: assignment.binding.nodePlanSHA256),
              group.status == .succeeded, group.groupKind == "lifecycle-v1", group.checkpoint == "verified",
              group.planHash == assignment.binding.nodePlanSHA256,
              group.operationID == assignment.clusterOperationUUID.uuidString.lowercased(),
              group.fencingToken == assignment.binding.fencingToken.uuidString.lowercased()
        else { throw ClusterEnrolledLinkError.unauthorizedPeer }
        let plan = try LifecyclePersistedIntentCodec.decode(group.intentJSONRedacted)
        guard plan.command == .up, plan.planSHA256 == group.planHash,
              plan.projectResourceUUID == entry.projectUUID.uuidString.lowercased(),
              plan.manifestSHA256 == assignment.binding.manifestSHA256,
              let scope = plan.clusterScope, scope.nodeUUID == assignment.nodeUUID,
              scope.operationUUID == assignment.clusterOperationUUID,
              scope.placementMapSHA256 == assignment.binding.placementMapSHA256,
              scope.assignmentGeneration == assignment.binding.generation,
              scope.fencingToken == assignment.binding.fencingToken else { throw ClusterEnrolledLinkError.unauthorizedPeer }
        let map = try ClusterSupersededStopPlan.placementMap(assignment.inputs, project: entry.projectUUID)
        guard let destination = entry.approvedDestination(for: assignment, in: map) else {
            throw ClusterEnrolledLinkError.unauthorizedPeer
        }
        let target = try NetworkHelperSocketHandoffTarget(projectUUID: entry.projectUUID,
            assignmentUUID: assignment.binding.assignmentUUID, nodeUUID: destination,
            serviceName: entry.service, port: entry.port)
        guard let placement = try destinations(for: target, assignment: assignment, ready: placements).first else {
            throw ClusterEnrolledLinkError.unauthorizedPeer
        }
        let authorize: @Sendable () throws -> Void = {
            try Task.checkCancellation()
            try peer.authorize()
            guard let (active, ready) = self.currentReadiness(for: assignment.binding, at: .now),
                  active.id == peer.id, ready.contains(placement),
                  try journal.current(project: entry.projectUUID) == assignment else {
                throw ClusterEnrolledLinkError.unauthorizedPeer
            }
        }
        try authorize()
        let audit = auditRecorder.map {
            ClusterExecutionWireAudit(recorder: $0, subject: assignment.nodeUUID.uuidString.lowercased(), side: .worker)
        }
        return RecordingGateway.Route(authorize: authorize) { local in
            let request = self.request(for: target, assignment: assignment, destination: placement, id: UUID())
            let opened = try await DaemonClusterServiceRelay.open(request, on: peer.link, audit: audit, authorize: authorize)
            defer { opened.stream.cancel() }
            try await self.store.events.withServiceTunnel(operationUUID: opened.operationUUID, nodeUUID: request.destinationNodeUUID) {
                try authorize()
                try await local.forward(stream: opened.stream, revalidate: authorize)
            }
        }
    }
}
#endif
