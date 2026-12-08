import Darwin
import Foundation
import HostwrightCore
import HostwrightNetworkHelperCore
import HostwrightRuntime

enum DaemonClusterGatewaySockets {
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
