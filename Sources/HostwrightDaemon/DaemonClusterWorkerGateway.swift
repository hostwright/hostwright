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
        let services = Set(manifest.services.filter { service in
            service.publishedPorts.contains { $0.protocolName == .tcp && $0.containerPortRange.upperBound >= 1_024 }
        }.map(\.name))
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
    ) throws -> (ClusterServiceRelayWire.Request, ClusterAcceptedAssignment, Peer) {
        let assignment = try requireScope(target)
        guard let (peer, placements) = currentReadiness(for: assignment.binding, at: now) else {
            throw ClusterEnrolledLinkError.unauthorizedPeer
        }
        try peer.authorize()
        return (try request(for: target, assignment: assignment, ready: placements), assignment, peer)
    }

    func route(_ target: NetworkHelperSocketHandoffTarget) throws -> (ClusterServiceRelayWire.Request, ClusterAcceptedAssignment) {
        let assignment = try requireScope(target)
        return (try request(for: target, assignment: assignment, ready: nil), assignment)
    }

    private func request(
        for target: NetworkHelperSocketHandoffTarget, assignment: ClusterAcceptedAssignment, ready: Set<UUID>?
    ) throws -> ClusterServiceRelayWire.Request {
        let manifest = try ManifestValidator.validated(assignment.inputs.canonicalManifest)
        let placement = try ClusterSupersededStopPlan.placementMap(assignment.inputs, project: target.projectUUID)
        guard let service = manifest.services.first(where: { $0.name == target.serviceName }),
              service.publishedPorts.contains(where: {
                  $0.protocolName == .tcp && $0.containerPortRange.contains(Int(target.port))
              }),
              let replica = placement.replicas.compactMap({ replica -> (index: Int, id: UUID)? in
                  guard replica.nodeUUID == target.nodeUUID, replica.serviceName == target.serviceName,
                        let id = UUID(uuidString: replica.placementID(projectUUID: placement.projectUUID)),
                        ready?.contains(id) ?? true else { return nil }
                  return (replica.replicaIndex, id)
              }).min(by: { $0.index < $1.index }) else {
            throw ClusterEnrolledLinkError.unauthorizedPeer
        }
        return ClusterServiceRelayWire.Request(
            requestUUID: target.requestUUID, projectUUID: target.projectUUID, operationUUID: assignment.clusterOperationUUID,
            sourceAssignmentUUID: assignment.binding.assignmentUUID, destinationNodeUUID: target.nodeUUID,
            placementID: replica.id, service: target.serviceName, port: target.port, release: HostwrightIdentity.version
        )
    }

    private func requireScope(_ target: NetworkHelperSocketHandoffTarget) throws -> ClusterAcceptedAssignment {
        try Task.checkCancellation()
        let project = target.projectUUID.uuidString.lowercased()
        guard target.socketKind == .gatewayTCP, let scope = target.gateway,
              let dns = try store.projectDNS.load(id: scope.dnsUUID.uuidString.lowercased()), dns.projectUUID == project,
              dns.generation == Int64(scope.generation), dns.fencingToken == scope.fencingToken.uuidString.lowercased(),
              dns.lifecycleState == .available, dns.finalizerState == .active, dns.lastReadyRecordSHA256 != nil,
              let assignment = try ClusterWorkerAssignmentJournal(store: store).current(project: target.projectUUID),
              assignment.binding.assignmentUUID == target.assignmentUUID,
              assignment.nodeUUID != target.nodeUUID else {
            throw ClusterEnrolledLinkError.unauthorizedPeer
        }
        let reservations = try store.networkPorts.loadProject(projectUUID: project).filter {
            $0.resourceUUID == dns.id && $0.providerID == dns.providerID && $0.providerGeneration == dns.providerGeneration &&
            $0.fencingToken == dns.fencingToken && $0.lifecycleState == .active && $0.finalizerState == .active &&
            $0.bindAddress == scope.listenAddress && $0.hostPort == Int(target.port) &&
            $0.containerPort == Int(target.port) && $0.protocolName == .tcp
        }
        guard reservations.count == 1 else { throw ClusterEnrolledLinkError.unauthorizedPeer }
        return assignment
    }

    private func forward(_ socket: NetworkHelperReceivedSocket) async throws {
        let (request, assignment, peer) = try readyRoute(socket.target, at: .now)
        let authorize: @Sendable () throws -> Void = {
            try peer.authorize()
            guard self.state.withLock({ $0.peer?.id }) == peer.id,
                  try self.requireScope(socket.target) == assignment else {
                throw ClusterEnrolledLinkError.unauthorizedPeer
            }
        }
        let audit = auditRecorder.map {
            ClusterExecutionWireAudit(recorder: $0, subject: assignment.nodeUUID.uuidString.lowercased(), side: .worker)
        }
        let opened = try await DaemonClusterServiceRelay.open(request, on: peer.link, audit: audit) {
            try authorize()
            guard let (current, placements) = self.currentReadiness(for: assignment.binding, at: .now),
                  current.id == peer.id, placements.contains(request.placementID) else { throw ClusterEnrolledLinkError.unauthorizedPeer }
        }
        defer { opened.stream.cancel() }
        try await socket.withDescriptor { descriptor in
            let local = try DaemonClusterServiceSocket.duplicateAcceptedSocket(descriptor)
            try authorize()
            try await store.events.withServiceTunnel(operationUUID: opened.operationUUID, nodeUUID: request.destinationNodeUUID) {
                try await local.forward(stream: opened.stream, revalidate: authorize)
            }
        }
    }
}
