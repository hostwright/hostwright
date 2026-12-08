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
            serviceName: String, port: UInt16, client: DaemonClusterServiceClient, timeout: Duration, splitTimeout: Bool = false,
            authorize: @escaping @Sendable () throws -> Void
        ) async throws -> DaemonClusterServiceClient.Connection {
            let deadline = ContinuousClock.now + timeout
            var refusal: any Error = NetworkHelperSocketHandoffError.refused
            for (index, destination) in destinations.enumerated() {
                try Task.checkCancellation()
                try authorize()
                let remaining = ContinuousClock.now.duration(to: deadline)
                guard remaining > .zero else { break }
                let query = ClusterWorkerReadinessCollection(targetNodeUUID: destination.nodeUUID, operationUUID: operation,
                    binding: binding, targets: [destination])
                let request = try ClusterWorkerServiceStreamRequest(sourceNodeUUID: source, target: query, serviceName: serviceName, port: port)
                do {
                    let budget = splitTimeout ? remaining / (destinations.count - index) : remaining
                    return try await client.open(request, timeout: budget, authorize: authorize)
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
            guard let ingress = target.ingress,
                  try DaemonClusterGatewaySockets.activeDNS(
                    project: project, id: ingress.dnsUUID, generation: ingress.generation, fence: ingress.fencingToken, store: store
                  ) != nil,
                  DaemonClusterGatewaySockets.permitsIngressRoute(target, scope: ingress, manifest: manifest) else {
                throw NetworkHelperSocketHandoffError.refused
            }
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
        return Route(source: authority.controlNodeUUID,
            destinations: DaemonClusterGatewaySockets.ingressOrder(scopes, for: target),
            binding: destination.binding, operation: destination.operation)
    }

    private func requireActiveGateway(
        _ target: NetworkHelperSocketHandoffTarget, scope: NetworkHelperSocketHandoffTarget.GatewayScope
    ) throws {
        guard let dns = try DaemonClusterGatewaySockets.activeDNS(
            project: target.projectUUID, id: scope.dnsUUID, generation: scope.generation, fence: scope.fencingToken, store: store
        ), try DaemonClusterGatewaySockets.hasActiveReservation(for: target, scope: scope, dns: dns, store: store) else {
            throw NetworkHelperSocketHandoffError.refused
        }
    }

    func forward(_ socket: NetworkHelperReceivedSocket) async throws {
        let target = socket.target
        let route = try requireRoute(target)
        let authorize: @Sendable () throws -> Void = {
            guard try requireRoute(target) == route else { throw NetworkHelperSocketHandoffError.refused }
        }
        let connection = try await route.open(serviceName: target.serviceName, port: target.port,
            client: services, timeout: NetworkHelperSocketHandoff.connectionBudget(for: target),
            splitTimeout: target.socketKind == .ingressUpstream, authorize: authorize)
        defer { connection.cancel() }
        try await socket.withDescriptor { descriptor in
            let local = try DaemonClusterServiceSocket.duplicateAcceptedSocket(descriptor)
            try await store.events.withServiceTunnel(operationUUID: route.operation, nodeUUID: target.nodeUUID) {
                try connection.check()
                try socket.confirmIngressConnection()
                try await connection.forward(local)
            }
        }
    }
}
