import Foundation
import HostwrightCluster
import HostwrightReconciler
import HostwrightState

enum DaemonClusterWorkerService {
    static func open(
        _ request: ClusterWorkerServiceStreamRequest, store: SQLiteStateStore, authority: ClusterWorkerAssignmentAuthority,
        collector: ClusterAssignedReadinessCollection, requireLiveSession: @escaping @Sendable () throws -> Void
    ) async throws -> @Sendable (ClusterQUICStream) async throws -> Void {
        let scope = request.target
        do {
            guard scope.targetNodeUUID == authority.nodeUUID else {
                throw ClusterEnrolledLinkError.unauthorizedPeer
            }
            return try await openAuthorized(request, store: store, authority: authority, collector: collector,
                                            requireLiveSession: requireLiveSession)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try? ClusterWorkerAssignmentJournal(store: store).recordServiceStreamDenial(
                binding: scope.binding, operation: scope.targetNodeUUID == authority.nodeUUID ? scope.operationUUID : nil,
                authority: authority, requireLiveSession: requireLiveSession
            )
            throw error
        }
    }

    private static func openAuthorized(
        _ request: ClusterWorkerServiceStreamRequest, store: SQLiteStateStore, authority: ClusterWorkerAssignmentAuthority,
        collector: ClusterAssignedReadinessCollection, requireLiveSession: @escaping @Sendable () throws -> Void
    ) async throws -> @Sendable (ClusterQUICStream) async throws -> Void {
        let scope = request.target
        guard scope.targets.count == 1, let target = scope.targets.first else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        func endpoint() async throws -> ClusterAssignedReadinessCollection.VerifiedServiceEndpoint {
            try requireLiveSession()
            return try await collector.serviceEndpoint(target, binding: scope.binding, operationUUID: scope.operationUUID,
                sourceNodeUUID: request.sourceNodeUUID, serviceName: request.serviceName, port: request.port, authority: authority)
        }
        let initial = try await endpoint()
        if initial.requiresReadiness {
            let facts = try await collector.collect([target], binding: scope.binding, operationUUID: scope.operationUUID, authority: authority)
            guard facts.count == 1, let fact = facts.first, fact.state == .ready,
                  fact.resourceUUID?.uuidString.lowercased() == initial.owner.resourceUUID else {
                throw ClusterEnrolledLinkError.unauthorizedPeer
            }
        }
        let journal = ClusterWorkerAssignmentJournal(store: store)
        let revalidate: @Sendable () throws -> Void = {
            try Task.checkCancellation()
            try requireLiveSession()
            try journal.requireCurrent(initial.assignment, authority: authority)
        }
        #if HOSTWRIGHT_TEST_RUNTIME
        if initial.inventory.authority == .testRecordingRuntimeLedger {
            guard let runtime = try collector.recordingServiceAdapter() as? HostwrightTestRecordingRuntime else {
                throw ClusterEnrolledLinkError.unauthorizedPeer
            }
            let localPort = try runtime.serviceMap.require(project: target.projectUUID, service: request.serviceName, port: request.port)
            let check: @Sendable () throws -> Void = {
                try revalidate()
                let owners = try store.ownership.clusterContainers(projectUUID: target.projectUUID, nodeUUID: target.nodeUUID)
                guard owners.filter({ $0.clusterPlacement?.placementID == target.placementID }) == [initial.owner] else {
                    throw ClusterAssignmentStateError.staleAssignment
                }
            }
            let socket = try await DaemonClusterServiceSocket.connect(to: "127.0.0.1", port: localPort,
                deadline: ContinuousClock.now + .seconds(3), authorize: check)
            let current = try await endpoint()
            guard current.inventory.authority == .testRecordingRuntimeLedger, current.owner == initial.owner,
                  ClusterNativeReplicaInstance(current.native) == ClusterNativeReplicaInstance(initial.native) else {
                throw ClusterAssignmentStateError.staleAssignment
            }
            try check()
            return { stream in
                try check()
                try await store.events.withServiceTunnel(operationUUID: scope.operationUUID, nodeUUID: target.nodeUUID) {
                    try await socket.forward(stream: stream, revalidate: check)
                }
            }
        }
        #endif
        return try await bridge(request, target: target, initial: initial, store: store, endpoint: endpoint, authorize: revalidate)
    }

    static func openControl(
        _ request: ClusterWorkerServiceStreamRequest, store: SQLiteStateStore, status: ClusterInitialUpJournal.ProjectStatus,
        authority: ClusterWorkerRemovalAuthority, collector: ClusterAssignedReadinessCollection,
        authorize: @escaping @Sendable () throws -> Void
    ) async throws -> @Sendable (ClusterQUICStream) async throws -> Void {
        let scope = request.target
        guard scope.targets.count == 1, let target = scope.targets.first else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        func endpoint() async throws -> ClusterAssignedReadinessCollection.VerifiedServiceEndpoint {
            try await collector.controlServiceEndpoint(target, expected: status, sourceNodeUUID: request.sourceNodeUUID,
                serviceName: request.serviceName, port: request.port, authority: authority, authorize: authorize)
        }
        let initial = try await endpoint()
        if initial.requiresReadiness {
            let facts = try await collector.collectControlUp([target], binding: scope.binding, operation: scope.operationUUID,
                authority: authority, authorize: authorize)
            guard facts.count == 1, let fact = facts.first, fact.state == .ready,
                  fact.resourceUUID?.uuidString.lowercased() == initial.owner.resourceUUID else {
                throw ClusterEnrolledLinkError.unauthorizedPeer
            }
        }
        let journal = ClusterInitialUpJournal(store: store)
        return try await bridge(request, target: target, initial: initial, store: store, endpoint: endpoint) {
            try authorize()
            guard try journal.requireControlAssignment(binding: scope.binding, operation: scope.operationUUID, authority: authority) == initial.assignment else {
                throw ClusterAssignmentStateError.staleAssignment
            }
        }
    }

    private static func bridge(
        _ request: ClusterWorkerServiceStreamRequest, target: ClusterDependencyTarget,
        initial: ClusterAssignedReadinessCollection.VerifiedServiceEndpoint, store: SQLiteStateStore,
        endpoint: () async throws -> ClusterAssignedReadinessCollection.VerifiedServiceEndpoint,
        authorize: @escaping @Sendable () throws -> Void
    ) async throws -> @Sendable (ClusterQUICStream) async throws -> Void {
        func routes(_ endpoint: ClusterAssignedReadinessCollection.VerifiedServiceEndpoint) throws -> [DaemonClusterServiceAddresses.Route] {
            try DaemonClusterServiceAddresses.ownedRoutes(container: endpoint.native, owner: endpoint.owner,
                networks: store.networks.listNetworks(projectUUID: target.projectUUID.uuidString.lowercased()), inventory: endpoint.inventory)
        }
        let revalidate: @Sendable () throws -> Void = {
            try Task.checkCancellation()
            try authorize()
            let owners = try store.ownership.clusterContainers(projectUUID: target.projectUUID, nodeUUID: target.nodeUUID)
            guard owners.filter({ $0.clusterPlacement?.placementID == target.placementID }) == [initial.owner] else {
                throw ClusterAssignmentStateError.staleAssignment
            }
        }

        let deadline = ContinuousClock.now + .seconds(3)
        for route in try routes(initial) {
            let requireRoute: @Sendable () throws -> Void = {
                try revalidate()
                try route.requireCurrent(in: store)
            }
            let socket: DaemonClusterServiceSocket
            do {
                socket = try await DaemonClusterServiceSocket.connect(to: route.address, port: request.port, deadline: deadline,
                    authorize: requireRoute)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                continue
            }
            let current = try await endpoint()
            guard current.owner == initial.owner,
                  ClusterNativeReplicaInstance(current.native) == ClusterNativeReplicaInstance(initial.native),
                  try routes(current).contains(where: { $0.address == route.address && route.matches($0.network) }) else {
                throw ClusterAssignmentStateError.staleAssignment
            }
            try requireRoute()
            return { stream in
                try requireRoute()
                try await store.events.withServiceTunnel(operationUUID: request.target.operationUUID, nodeUUID: target.nodeUUID) {
                    try await socket.forward(stream: stream, revalidate: requireRoute)
                }
            }
        }
        throw ClusterEnrolledLinkError.unauthorizedPeer
    }
}
