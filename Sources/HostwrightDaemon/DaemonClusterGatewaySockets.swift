import Darwin
import Foundation
import HostwrightCore
import HostwrightManifest
import HostwrightNetworkHelperCore
import HostwrightRuntime
import HostwrightState

enum DaemonClusterGatewaySockets {
    static func ingressOrder<Replica>(_ replicas: [Replica], for target: NetworkHelperSocketHandoffTarget) -> [Replica] {
        guard target.socketKind == .ingressUpstream, replicas.count > 1 else { return replicas }
        let bytes = target.requestUUID.uuid
        let seed = (UInt32(bytes.12) << 24) | (UInt32(bytes.13) << 16) | (UInt32(bytes.14) << 8) | UInt32(bytes.15)
        let start = Int(seed) % replicas.count
        return Array(replicas[start...]) + Array(replicas[..<start])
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

    static func activeDNS(project: UUID, id: UUID, generation: Int, fence: UUID, store: SQLiteStateStore) throws -> ProjectDNSStateRecord? {
        guard let dns = try store.projectDNS.load(id: id.uuidString.lowercased()), dns.projectUUID == project.uuidString.lowercased(),
              dns.generation == Int64(generation), dns.fencingToken == fence.uuidString.lowercased(),
              dns.lifecycleState == .available, dns.finalizerState == .active, dns.lastReadyRecordSHA256 != nil else { return nil }
        return dns
    }

    static func hasActiveReservation(
        for target: NetworkHelperSocketHandoffTarget, scope: NetworkHelperSocketHandoffTarget.GatewayScope,
        dns: ProjectDNSStateRecord, store: SQLiteStateStore
    ) throws -> Bool {
        let port = Int(target.port)
        let reservations = try store.networkPorts.loadProject(projectUUID: target.projectUUID.uuidString.lowercased())
        return reservations.count(where: {
            $0.resourceUUID == dns.id && $0.providerID == dns.providerID && $0.providerGeneration == dns.providerGeneration
                && $0.fencingToken == dns.fencingToken && $0.lifecycleState == .active && $0.finalizerState == .active
                && $0.bindAddress == scope.listenAddress && $0.hostPort == port && $0.containerPort == port && $0.protocolName == .tcp
        }) == 1
    }

    static func run(
        installation: HostwrightLocalPathResolution, executable: URL,
        authorize: @escaping @Sendable (NetworkHelperSocketHandoffTarget) throws -> Void,
        forward: @escaping @Sendable (NetworkHelperReceivedSocket) async throws -> Void
    ) async throws {
        let runtime = URL(fileURLWithPath: installation.layout.runtimeDirectory, isDirectory: true)
            .appendingPathComponent("network-helper", isDirectory: true)
        let helper = NetworkHelperClient(configuration: .init(
            executableURL: executable.deletingLastPathComponent().appendingPathComponent("hostwright-network-helper"),
            runtimeDirectoryURL: runtime, stateDatabaseURL: URL(fileURLWithPath: installation.stateDatabasePath)
        ))
        let directory = try ContainerizationHelperRuntimeDirectory.prepare(
            at: runtime, socketName: NetworkHelperSocketHandoff.socketName, createIfMissing: false
        )
        let listener = try directory.makeListeningSocket()
        defer { try? listener.closeAndRemove() }
        let queue = NetworkHelperSocketHandoffQueue()
        defer { queue.removeAll() }

        try await withThrowingTaskGroup(of: Void.self) { tasks in
            tasks.addTask { try await receive(on: listener.descriptor, helper: helper, queue: queue, authorize: authorize) }
            tasks.addTask { await dispatch(from: queue, authorize: authorize, forward: forward) }
            defer { tasks.cancelAll() }
            _ = try await tasks.next()
        }
    }

    private static func receive(
        on listener: Int32, helper: NetworkHelperClient, queue: NetworkHelperSocketHandoffQueue,
        authorize: @escaping @Sendable (NetworkHelperSocketHandoffTarget) throws -> Void
    ) async throws {
        while !Task.isCancelled {
            let descriptor = Darwin.accept(listener, nil, nil)
            if descriptor < 0 && errno == EINTR { continue }
            if descriptor < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                try await Task.sleep(for: .milliseconds(25))
                continue
            }
            guard descriptor >= 0 else { throw NetworkHelperSocketHandoffError.invalidSocket }
            defer { Darwin.close(descriptor) }
            guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 else { continue }
            do {
                let peer = try NetworkHelperPeerSecurity.validateSameUser(connectionDescriptor: descriptor)
                let helperPID = try await helper.connectedProcessID()
                guard peer == helperPID else { throw NetworkHelperSocketHandoffError.refused }
                try NetworkHelperSocketHandoff.receive(fromHelper: descriptor, helperPID: helperPID, into: queue, authorize: authorize)
            } catch is CancellationError {
                throw CancellationError()
            } catch {}
        }
    }

    static func dispatch(
        from queue: NetworkHelperSocketHandoffQueue, authorize: @escaping @Sendable (NetworkHelperSocketHandoffTarget) throws -> Void,
        forward: @escaping @Sendable (NetworkHelperReceivedSocket) async throws -> Void
    ) async {
        await withTaskGroup(of: Void.self) { active in
            var outstanding = 0
            defer { active.cancelAll() }
            while !Task.isCancelled {
                if outstanding == NetworkHelperSocketHandoffQueue.capacity {
                    _ = await active.next()
                    outstanding -= 1
                }
                guard !Task.isCancelled else { return }
                guard let socket = queue.pop() else {
                    do { try await Task.sleep(for: .milliseconds(25)) }
                    catch { return }
                    continue
                }
                outstanding += 1
                active.addTask {
                    defer { socket.cancel() }
                    do {
                        try authorize(socket.target)
                        try Task.checkCancellation()
                        try await forward(socket)
                    } catch {}
                }
            }
        }
    }
}
