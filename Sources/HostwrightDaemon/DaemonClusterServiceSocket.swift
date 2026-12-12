import Darwin
import Dispatch
import Foundation
import HostwrightCluster
import HostwrightObservability
import HostwrightState
import Synchronization

final class DaemonClusterServiceSocket: Sendable {
    private let descriptor: Int32

    private init(descriptor: Int32) { self.descriptor = descriptor }
    deinit { Darwin.close(descriptor) }

    private enum SocketError: Error { case unavailable }

    static func duplicateAcceptedSocket(_ descriptor: Int32) throws -> DaemonClusterServiceSocket {
        let copy = fcntl(descriptor, F_DUPFD_CLOEXEC, 0)
        guard copy >= 0 else { throw SocketError.unavailable }
        let socket = DaemonClusterServiceSocket(descriptor: copy)
        var noSignal: Int32 = 1
        guard setsockopt(copy, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw SocketError.unavailable
        }
        return socket
    }

    static func connect(
        to address: String, port: UInt16, deadline: ContinuousClock.Instant, authorize: @Sendable () throws -> Void = {}
    ) async throws -> DaemonClusterServiceSocket {
        try Task.checkCancellation()
        try authorize()
        let family: Int32 = address.contains(":") ? AF_INET6 : AF_INET
        let descriptor = Darwin.socket(family, SOCK_STREAM, IPPROTO_TCP)
        guard descriptor >= 0 else { throw SocketError.unavailable }
        let socket = DaemonClusterServiceSocket(descriptor: descriptor)
        let flags = fcntl(descriptor, F_GETFL)
        var noSignal: Int32 = 1
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0,
              fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0,
              setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw SocketError.unavailable
        }
        let result: Int32
        if family == AF_INET6 {
            var peer = sockaddr_in6()
            peer.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            peer.sin6_family = sa_family_t(family)
            peer.sin6_port = port.bigEndian
            guard inet_pton(family, address, &peer.sin6_addr) == 1 else { throw SocketError.unavailable }
            try authorize()
            result = connect(descriptor, to: &peer)
        } else {
            var peer = sockaddr_in()
            peer.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            peer.sin_family = sa_family_t(family)
            peer.sin_port = port.bigEndian
            guard inet_pton(family, address, &peer.sin_addr) == 1 else { throw SocketError.unavailable }
            try authorize()
            result = connect(descriptor, to: &peer)
        }
        if result == 0 {
            try authorize()
            return socket
        }
        guard errno == EINPROGRESS else { throw SocketError.unavailable }
        while .now < deadline {
            try Task.checkCancellation()
            var event = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
            let ready = Darwin.poll(&event, 1, 0)
            if ready < 0 && errno == EINTR { continue }
            guard ready >= 0 else { throw SocketError.unavailable }
            if ready > 0 {
                var error: Int32 = 0
                var length = socklen_t(MemoryLayout<Int32>.size)
                guard event.revents & Int16(POLLOUT) != 0, getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &error, &length) == 0,
                      error == 0 else { throw SocketError.unavailable }
                try authorize()
                return socket
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw SocketError.unavailable
    }

    private static func connect<Address>(_ descriptor: Int32, to peer: inout Address) -> Int32 {
        withUnsafePointer(to: &peer) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<Address>.size))
            }
        }
    }

    private func receive() async throws -> Data? {
        var buffer = [UInt8](repeating: 0, count: ClusterQUICStream.maximumChunkBytes)
        while true {
            try Task.checkCancellation()
            let count = buffer.withUnsafeMutableBytes { Darwin.recv(descriptor, $0.baseAddress, $0.count, MSG_DONTWAIT) }
            if count == 0 { return nil }
            if count > 0 { return Data(buffer.prefix(count)) }
            if errno == EINTR { continue }
            guard errno == EAGAIN || errno == EWOULDBLOCK else { throw SocketError.unavailable }
            try await Self.waitForSocket(DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: .global()))
        }
    }

    private func send(_ bytes: Data, revalidate: @Sendable () async throws -> Void) async throws {
        var offset = 0
        while offset < bytes.count {
            try Task.checkCancellation()
            try await revalidate()
            let count = bytes.withUnsafeBytes { buffer in
                Darwin.send(descriptor, buffer.baseAddress?.advanced(by: offset), buffer.count - offset, MSG_DONTWAIT)
            }
            if count > 0 {
                offset += count
                continue
            }
            if count < 0 && errno == EINTR { continue }
            guard count < 0, errno == EAGAIN || errno == EWOULDBLOCK else { throw SocketError.unavailable }
            try await Self.waitForSocket(DispatchSource.makeWriteSource(fileDescriptor: descriptor, queue: .global()))
        }
    }

    private static func waitForSocket(_ source: any DispatchSourceProtocol & Sendable) async throws {
        let active = Mutex(false)
        await withTaskCancellationHandler {
            await withCheckedContinuation { (ready: CheckedContinuation<Void, Never>) in
                active.withLock { started in
                    source.setEventHandler { source.cancel() }
                    // Await unregistration before releasing the socket descriptor.
                    source.setCancelHandler { ready.resume() }
                    source.activate()
                    started = true
                }
                if Task.isCancelled { source.cancel() }
            }
        } onCancel: {
            if active.withLock({ $0 }) { source.cancel() }
        }
        try Task.checkCancellation()
    }

    func forward(
        stream: ClusterQUICStream, revalidate: @escaping @Sendable () async throws -> Void
    ) async throws {
        try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: Void.self) { tasks in
                tasks.addTask {
                    while let chunk = try await stream.receive(maximumBytes: ClusterQUICStream.maximumChunkBytes) {
                        try await self.send(chunk, revalidate: revalidate)
                    }
                    try await revalidate()
                    guard shutdown(self.descriptor, SHUT_WR) == 0 || errno == ENOTCONN else {
                        throw SocketError.unavailable
                    }
                }
                tasks.addTask {
                    while let chunk = try await self.receive() {
                        try await revalidate()
                        try await stream.send(chunk, priority: .bulk)
                    }
                    try await revalidate()
                    try await stream.finishSending()
                }
                tasks.addTask {
                    while true {
                        try await Task.sleep(for: .seconds(1))
                        try await revalidate()
                    }
                }
                defer { tasks.cancelAll() }
                do {
                    _ = try await tasks.next()
                    _ = try await tasks.next()
                } catch {
                    stream.cancel()
                    self.cancel()
                    throw error
                }
            }
        } onCancel: {
            stream.cancel()
            self.cancel()
        }
    }

    func cancel() { _ = Darwin.shutdown(descriptor, SHUT_RDWR) }
}

extension EventLedger {
    func withServiceTunnel(operationUUID: UUID, nodeUUID: UUID, forward: () async throws -> Void) async throws {
        let operation = ClusterOperationContext(clusterOperationUUID: operationUUID)
        try? appendClusterEvent(.tunnelOpened, operation: operation, nodeUUID: nodeUUID)
        do {
            try await forward()
        } catch {
            await recordTunnelClose(operation, nodeUUID: nodeUUID)
            throw error
        }
        await recordTunnelClose(operation, nodeUUID: nodeUUID)
    }

    private func recordTunnelClose(_ operation: ClusterOperationContext, nodeUUID: UUID) async {
        // SQLite interrupts writes made by a cancelled task.
        await Task.detached {
            try? appendClusterEvent(.tunnelClosed, operation: operation, nodeUUID: nodeUUID)
        }.value
    }
}

#if HOSTWRIGHT_TEST_RUNTIME
extension DaemonClusterServiceSocket {
    /// Fixed proof workload protocol. No URL loading, redirects, proxies or cookies.
    static func checkRecordingReadiness(port: UInt16, timeout: Duration) async throws -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        return try await withQUICTimeout(timeout) {
            let socket = try await connect(to: "127.0.0.1", port: port, deadline: deadline)
            defer { socket.cancel() }
            let request = "GET /readyz HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\n\r\n"
            try await socket.send(Data(request.utf8), revalidate: {})
            var response = Data()
            while let bytes = try await socket.receive() {
                guard response.count + bytes.count <= 4096 else { return false }
                response.append(bytes)
            }
            return isRecordingReady(response)
        }
    }

    static func isRecordingReady(_ data: Data) -> Bool {
        guard data.count <= 4096, let wire = String(data: data, encoding: .ascii) else { return false }
        let parts = wire.components(separatedBy: "\r\n\r\n")
        guard parts.count == 2, parts[1] == "ready\n" else { return false }
        let headers = parts[0].components(separatedBy: "\r\n")
        guard headers.first == "HTTP/1.1 200 OK" else { return false }
        let framing = headers.dropFirst().map { $0.lowercased() }.filter {
            $0.hasPrefix("content-length") || $0.hasPrefix("transfer-encoding")
        }
        return framing == ["content-length: 6"]
    }
}
#endif
