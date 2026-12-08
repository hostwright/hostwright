import Foundation
import HostwrightCluster
import HostwrightCore
import HostwrightManifest
import HostwrightNetworkHelperCore
import HostwrightReconciler
import HostwrightState

struct DaemonClusterControlGateway: Sendable {
    struct Route: Equatable, Sendable {
        let source: UUID
        let destinations: [ClusterDependencyTarget]
        let binding: ClusterAssignmentBinding
        let operation: UUID

        func open(
            serviceName: String, port: UInt16, client: DaemonClusterServiceClient, timeout: Duration,
            authorize: @escaping @Sendable () throws -> Void
        ) async throws -> DaemonClusterServiceClient.Connection {
            let deadline = ContinuousClock.now + timeout
            var refusal: any Error = NetworkHelperSocketHandoffError.refused
            for destination in destinations {
                try Task.checkCancellation()
                try authorize()
                let remaining = ContinuousClock.now.duration(to: deadline)
                guard remaining > .zero else { break }
                let query = ClusterWorkerReadinessCollection(targetNodeUUID: destination.nodeUUID, operationUUID: operation,
                    binding: binding, targets: [destination])
                let request = try ClusterWorkerServiceStreamRequest(sourceNodeUUID: source, target: query, serviceName: serviceName, port: port)
                do {
                    return try await client.open(request, timeout: remaining, authorize: authorize)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    refusal = error
                }
            }
            throw refusal
        }
    }

    let store: SQLiteStateStore
    let services: DaemonClusterServiceClient

    func run(installation: HostwrightLocalPathResolution, executable: URL) async {
        while !Task.isCancelled {
            do {
                try await DaemonClusterGatewaySockets.run(installation: installation, executable: executable) { target in
                    _ = try requireRoute(target)
                } forward: { socket in
                    try await forward(socket)
                }
            } catch is CancellationError {
                return
            } catch {
                do { try await Task.sleep(for: .seconds(10)) }
                catch { return }
            }
        }
    }

    func requireRoute(_ target: NetworkHelperSocketHandoffTarget) throws -> Route {
        try Task.checkCancellation()
        let project = target.projectUUID
        guard let authority = try ClusterWorkerRemovalRepository(store: store).controlAuthority(),
              target.nodeUUID != authority.controlNodeUUID,
              let current = try ClusterInitialUpJournal(store: store).projectStatus(project: project, authority: authority),
              current.operationKind == "up",
              let source = current.nodes[authority.controlNodeUUID], source.binding.assignmentUUID == target.assignmentUUID,
              source.outcome == .executed,
              let destination = current.nodes[target.nodeUUID], destination.outcome == .executed else {
            throw NetworkHelperSocketHandoffError.refused
        }
        let manifest = try ManifestValidator.validated(current.inputs.canonicalManifest)
        switch target.socketKind {
        case .gatewayTCP:
            guard let gateway = target.gateway, let service = manifest.services.first(where: { $0.name == target.serviceName }),
                  service.publishedPorts.contains(where: { $0.protocolName == .tcp && $0.containerPortRange.contains(Int(target.port)) }) else {
                throw NetworkHelperSocketHandoffError.refused
            }
            try requireActiveGateway(target, scope: gateway)
        case .ingressUpstream:
            guard let ingress = target.ingress, Self.permitsIngressRoute(target, scope: ingress, manifest: manifest) else {
                throw NetworkHelperSocketHandoffError.refused
            }
            _ = try requireActiveDNS(project: project, id: ingress.dnsUUID, generation: ingress.generation, fence: ingress.fencingToken)
        }
        let placement = try ClusterSupersededStopPlan.placementMap(current.inputs, project: project)
        let replicas = placement.replicas.filter { $0.nodeUUID == target.nodeUUID && $0.serviceName == target.serviceName }
            .sorted { $0.replicaIndex < $1.replicaIndex }
        guard !replicas.isEmpty else { throw NetworkHelperSocketHandoffError.refused }
        let scopes = try replicas.map { replica in
            guard let placementID = UUID(uuidString: replica.placementID(projectUUID: project)) else {
                throw NetworkHelperSocketHandoffError.refused
            }
            return try ClusterDependencyTarget(projectUUID: project, nodeUUID: target.nodeUUID, placementID: placementID,
                placementEpoch: replica.epoch, assignmentGeneration: destination.binding.generation)
        }
        return Route(source: authority.controlNodeUUID, destinations: scopes, binding: destination.binding, operation: destination.operation)
    }

    static func permitsIngressRoute(
        _ target: NetworkHelperSocketHandoffTarget, scope: NetworkHelperSocketHandoffTarget.IngressScope, manifest: HostwrightManifest
    ) -> Bool {
        guard let listener = manifest.ingress[scope.listenerName] else { return false }
        return listener.routes.count(where: {
            $0.hostname == scope.hostname && $0.pathPrefix == scope.pathPrefix && $0.protocolName == scope.protocolName
                && $0.methods.contains(scope.method) && $0.targetService == target.serviceName && $0.targetPort == Int(target.port)
        }) == 1
    }

    private func requireActiveDNS(project: UUID, id: UUID, generation: Int, fence: UUID) throws -> ProjectDNSStateRecord {
        guard let dns = try store.projectDNS.load(id: id.uuidString.lowercased()), dns.projectUUID == project.uuidString.lowercased(),
              dns.generation == Int64(generation), dns.fencingToken == fence.uuidString.lowercased(),
              dns.lifecycleState == .available, dns.finalizerState == .active, dns.lastReadyRecordSHA256 != nil else {
            throw NetworkHelperSocketHandoffError.refused
        }
        return dns
    }

    private func requireActiveGateway(
        _ target: NetworkHelperSocketHandoffTarget, scope: NetworkHelperSocketHandoffTarget.GatewayScope
    ) throws {
        let project = target.projectUUID.uuidString.lowercased()
        let dns = try requireActiveDNS(project: target.projectUUID, id: scope.dnsUUID, generation: scope.generation, fence: scope.fencingToken)
        let reservations = try store.networkPorts.loadProject(projectUUID: project).filter {
            $0.resourceUUID == dns.id && $0.providerID == dns.providerID && $0.providerGeneration == dns.providerGeneration
                && $0.fencingToken == dns.fencingToken && $0.lifecycleState == .active && $0.finalizerState == .active
                && $0.bindAddress == scope.listenAddress && $0.hostPort == Int(target.port) && $0.protocolName == .tcp
        }
        guard reservations.count == 1 else { throw NetworkHelperSocketHandoffError.refused }
    }

    private func forward(_ socket: NetworkHelperReceivedSocket) async throws {
        let target = socket.target
        let route = try requireRoute(target)
        let authorize: @Sendable () throws -> Void = {
            guard try requireRoute(target) == route else { throw NetworkHelperSocketHandoffError.refused }
        }
        let connection = try await route.open(serviceName: target.serviceName, port: target.port,
            client: services, timeout: .seconds(5), authorize: authorize)
        defer { connection.cancel() }
        try await socket.withDescriptor { descriptor in
            let local = try DaemonClusterServiceSocket.duplicateAcceptedSocket(descriptor)
            try await store.events.withServiceTunnel(operationUUID: route.operation, nodeUUID: target.nodeUUID) {
                try await connection.forward(local)
            }
        }
    }
}
