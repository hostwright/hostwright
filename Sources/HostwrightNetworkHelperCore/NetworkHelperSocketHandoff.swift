import Darwin
import Foundation
import HostwrightRuntime
import HostwrightSocketSupport
import Synchronization

public enum NetworkHelperSocketHandoffError: Error, Equatable, Sendable {
    case invalidTarget, invalidSocket, timedOut, refused, queueFull
}

public struct NetworkHelperSocketHandoffTarget: Codable, Equatable, Sendable {
    public enum SocketKind: String, Codable, Sendable {
        case gatewayTCP, ingressUpstream
    }

    public let requestUUID: UUID
    public let projectUUID: UUID
    public let assignmentUUID: UUID
    public let nodeUUID: UUID
    public let serviceName: String
    public let port: UInt16
    public let socketKind: SocketKind

    public init(
        requestUUID: UUID = UUID(), projectUUID: UUID, assignmentUUID: UUID, nodeUUID: UUID, serviceName: String, port: UInt16,
        socketKind: SocketKind = .gatewayTCP
    ) throws {
        self.requestUUID = requestUUID
        self.projectUUID = projectUUID
        self.assignmentUUID = assignmentUUID
        self.nodeUUID = nodeUUID
        self.serviceName = serviceName
        self.port = port
        self.socketKind = socketKind
        try validate()
    }

    fileprivate func validate() throws {
        guard port > 0, serviceName.wholeMatch(of: /[a-z0-9][a-z0-9-]{0,62}/) != nil else {
            throw NetworkHelperSocketHandoffError.invalidTarget
        }
    }
}

public final class NetworkHelperReceivedSocket: Sendable {
    public let target: NetworkHelperSocketHandoffTarget
    private let descriptor: Int32

    init(target: NetworkHelperSocketHandoffTarget, descriptor: Int32) {
        self.target = target
        self.descriptor = descriptor
    }

    deinit { Darwin.close(descriptor) }

    public func withDescriptor<T>(_ use: (Int32) async throws -> T) async rethrows -> T {
        defer { withExtendedLifetime(self) {} }
        return try await use(descriptor)
    }

    package func cancel() { _ = Darwin.shutdown(descriptor, SHUT_RDWR) }
}

public final class NetworkHelperSocketHandoffQueue: Sendable {
    public static let capacity = 32
    private static let replayWindowMilliseconds: Int64 = 30_000
    private static let maximumRecentRequests = 512

    private struct Pending {
        var sockets: [NetworkHelperReceivedSocket] = []
        var reservations: [UUID: UUID] = [:]
        var recent: [UUID: Int64] = [:]
    }

    private let state = Mutex(Pending())

    public init() {}

    func insert(_ socket: NetworkHelperReceivedSocket, acknowledge: () throws -> Void) throws {
        let request = socket.target.requestUUID
        let reservation = UUID()
        try state.withLock { pending in
            let now = NetworkHelperConnectionHandler.monotonicMilliseconds()
            pending.recent = pending.recent.filter { $0.value > now }
            guard pending.sockets.count + pending.reservations.count < Self.capacity,
                  pending.recent.count + pending.reservations.count < Self.maximumRecentRequests,
                  pending.reservations[request] == nil, pending.recent[request] == nil,
                  !pending.sockets.contains(where: { $0.target.requestUUID == request }) else {
                throw NetworkHelperSocketHandoffError.queueFull
            }
            pending.reservations[request] = reservation
        }
        defer {
            state.withLock { pending in
                if pending.reservations[request] == reservation { pending.reservations[request] = nil }
            }
        }
        try acknowledge()
        try state.withLock { pending in
            guard pending.reservations[request] == reservation else { throw NetworkHelperSocketHandoffError.refused }
            pending.reservations[request] = nil
            pending.sockets.append(socket)
            pending.recent[request] = NetworkHelperConnectionHandler.monotonicMilliseconds() + Self.replayWindowMilliseconds
        }
    }

    public func pop() -> NetworkHelperReceivedSocket? {
        state.withLock { $0.sockets.isEmpty ? nil : $0.sockets.removeFirst() }
    }

    public func removeAll() { state.withLock { $0 = Pending() } }
}

public enum NetworkHelperSocketHandoff {
    private static let timeoutMilliseconds: Int64 = 5_000
    private static let maximumFrameBytes = 1_024
    public static let socketName = "handoff.sock"

    private struct Receipt: Codable {
        let requestUUID: UUID
        let accepted: Bool
    }

    public static func send(
        target: NetworkHelperSocketHandoffTarget, dataDescriptor: Int32, daemonRuntimeDirectory: URL,
        maximumWaitMilliseconds: Int64 = 5_000
    ) throws {
        let milliseconds = min(maximumWaitMilliseconds, timeoutMilliseconds)
        guard milliseconds > 0 else { throw NetworkHelperSocketHandoffError.timedOut }
        let deadline = NetworkHelperConnectionHandler.monotonicMilliseconds() + milliseconds
        let directory = try ContainerizationHelperRuntimeDirectory.prepare(
            at: daemonRuntimeDirectory, socketName: socketName, createIfMissing: false
        )
        try directory.withConnectedSocket(timeoutMilliseconds: Int32(milliseconds)) { channel in
            try send(target: target, dataDescriptor: dataDescriptor, toDaemon: channel, by: deadline) { descriptor in
                let daemon = try NetworkHelperPeerSecurity.validateSameUser(connectionDescriptor: descriptor)
                try NetworkHelperPeerSecurity.validateLiveProcess(processID: daemon, allowedIdentifiers: ["hostwrightd"])
            }
        }
    }

    // The caller closes its copy after the transfer attempt, including an ambiguous receipt.
    static func send(
        target: NetworkHelperSocketHandoffTarget, dataDescriptor: Int32, toDaemon channel: Int32, by deadline: Int64,
        authenticate: (Int32) throws -> Void
    ) throws {
        try authenticate(channel)
        try target.validate()
        let isValidDescriptor = switch target.socketKind {
        case .gatewayTCP: hw_is_connected_tcp_socket(dataDescriptor) == 1
        case .ingressUpstream: hw_is_connected_unnamed_unix_socket(dataDescriptor) == 1
        }
        guard isValidDescriptor else { throw NetworkHelperSocketHandoffError.invalidSocket }
        try configure(channel)
        try write(target, to: channel, by: deadline)
        try transfer(channel, events: Int16(POLLOUT), by: deadline) { hw_send_socket_descriptor(channel, dataDescriptor) }
        let receipt = try read(Receipt.self, from: channel, by: deadline)
        guard receipt.requestUUID == target.requestUUID, receipt.accepted else { throw NetworkHelperSocketHandoffError.refused }
    }

    public static func receive(
        fromHelper channel: Int32, helperPID: pid_t, into queue: NetworkHelperSocketHandoffQueue,
        authorize: (NetworkHelperSocketHandoffTarget) throws -> Void
    ) throws {
        try receive(fromHelper: channel, helperPID: helperPID, into: queue, authenticator: .production(), authorize: authorize)
    }

    static func receive(
        fromHelper channel: Int32, helperPID: pid_t, into queue: NetworkHelperSocketHandoffQueue,
        authenticator: NetworkHelperServerPeerAuthenticator, authorize: (NetworkHelperSocketHandoffTarget) throws -> Void
    ) throws {
        guard helperPID > 0 else { throw NetworkHelperSocketHandoffError.refused }
        try authenticator.validate(connectionDescriptor: channel, expectedProcessID: helperPID)
        try configure(channel)
        let deadline = NetworkHelperConnectionHandler.monotonicMilliseconds() + timeoutMilliseconds
        let target = try read(NetworkHelperSocketHandoffTarget.self, from: channel, by: deadline)
        try target.validate()
        var data: Int32 = -1
        try transfer(channel, events: Int16(POLLIN), by: deadline) {
            hw_receive_socket_descriptor(channel, target.socketKind == .ingressUpstream ? 1 : 0, &data)
        }
        let received = NetworkHelperReceivedSocket(target: target, descriptor: data)
        do {
            try configure(data)
            try authorize(target)
            try queue.insert(received) {
                try write(Receipt(requestUUID: target.requestUUID, accepted: true), to: channel, by: deadline)
            }
        } catch {
            try? write(Receipt(requestUUID: target.requestUUID, accepted: false), to: channel, by: deadline)
            throw error
        }
    }

    private static func transfer(_ channel: Int32, events: Int16, by deadline: Int64, perform: () -> Int32) throws {
        while true {
            let remaining = deadline - NetworkHelperConnectionHandler.monotonicMilliseconds()
            guard remaining > 0 else { throw NetworkHelperSocketHandoffError.timedOut }
            var descriptor = pollfd(fd: channel, events: events, revents: 0)
            let ready = Darwin.poll(&descriptor, 1, Int32(remaining))
            if ready < 0, errno == EINTR { continue }
            if ready == 0 { throw NetworkHelperSocketHandoffError.timedOut }
            guard ready > 0 else { throw NetworkHelperSocketHandoffError.invalidSocket }
            if perform() == 0 { return }
            guard [EINTR, EAGAIN, EWOULDBLOCK].contains(errno) else { throw NetworkHelperSocketHandoffError.invalidSocket }
        }
    }

    private static func read<T: Codable>(_ type: T.Type, from channel: Int32, by deadline: Int64) throws -> T {
        let remaining = deadline - NetworkHelperConnectionHandler.monotonicMilliseconds()
        guard remaining > 0 else { throw NetworkHelperSocketHandoffError.timedOut }
        let frame = try NetworkHelperConnectionHandler.readFrame(
            descriptor: channel, timeoutMilliseconds: remaining, maximumFrameBytes: maximumFrameBytes
        )
        return try NetworkHelperCanonicalJSON.decodeFrame(type, from: frame)
    }

    private static func write<T: Encodable>(_ value: T, to channel: Int32, by deadline: Int64) throws {
        let frame = try NetworkHelperCanonicalJSON.frame(value)
        try NetworkHelperConnectionHandler.writeAll(descriptor: channel, data: frame, deadlineMilliseconds: deadline)
    }

    private static func configure(_ channel: Int32) throws {
        var enabled: Int32 = 1
        let flags = fcntl(channel, F_GETFL)
        guard flags >= 0, fcntl(channel, F_SETFL, flags | O_NONBLOCK) == 0,
              setsockopt(channel, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw NetworkHelperSocketHandoffError.invalidSocket
        }
    }
}
