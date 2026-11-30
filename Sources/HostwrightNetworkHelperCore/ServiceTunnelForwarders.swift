import Dispatch
import Foundation
import HostwrightNetworking
import Network

final class HostwrightTunnelServiceForwarder:
    @unchecked Sendable
{
    private static let operationTimeoutMilliseconds:
        Int64 = 5_000
    private static let acceptPollMilliseconds:
        Int64 = 250

    private let listener: HostwrightServiceTunnelListener
    private let target: HostwrightTunnelEndpoint
    private let queue = DispatchQueue(
        label: "dev.hostwright.service-tunnel.forwarder",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private let lock = NSLock()
    private var stopped = false
    private var connections:
        [HostwrightServiceTunnelConnection] = []

    init(
        listener: HostwrightServiceTunnelListener,
        target: HostwrightTunnelEndpoint
    ) {
        self.listener = listener
        self.target = target
    }

    func start() {
        queue.async { [weak self] in
            self?.acceptLoop()
        }
    }

    func stop() {
        let snapshot = lock.withLock {
            stopped = true
            let values = connections
            connections.removeAll()
            return values
        }
        listener.stop()
        snapshot.forEach { $0.cancel() }
    }

    private func acceptLoop() {
        while !lock.withLock({ stopped }) {
            do {
                let connection = try listener.next(
                    deadlineUnixMilliseconds:
                        HostwrightServiceTunnelConnection
                            .nowMilliseconds()
                        + Self.acceptPollMilliseconds
                )
                let admitted = lock.withLock {
                    guard !stopped else {
                        return false
                    }
                    connections.append(connection)
                    return true
                }
                guard admitted else {
                    connection.cancel()
                    continue
                }
                queue.async { [weak self] in
                    self?.forward(connection)
                }
            } catch HostwrightTunnelSocketError
                .deadlineExceeded {
                continue
            } catch {
                if !lock.withLock({ stopped }) {
                    Thread.sleep(forTimeInterval: 0.05)
                }
            }
        }
    }

    private func forward(_ tunnel: HostwrightServiceTunnelConnection) {
        do {
            let service = try connectService()
            HostwrightTunnelForwarding(socket: service, tunnel: tunnel).start(on: queue) { [weak self] in
                self?.remove(tunnel)
            }
        } catch {
            tunnel.cancel()
            remove(tunnel)
        }
    }

    private func remove(_ tunnel: HostwrightServiceTunnelConnection) {
        lock.withLock { connections.removeAll { $0 === tunnel } }
    }

    private func connectService()
        throws -> NetworkHelperTLSConnection
    {
        guard let port = NWEndpoint.Port(
            rawValue: UInt16(target.port)
        ) else {
            throw HostwrightTunnelSocketError.connectionFailed
        }
        let raw = NWConnection(
            host: NWEndpoint.Host(target.host),
            port: port,
            using: .tcp
        )
        let connection = NetworkHelperTLSConnection(
            connection: raw,
            label: "service-tunnel-target"
        )
        guard connection.start(
            timeoutMilliseconds:
                Self.operationTimeoutMilliseconds
        ) else {
            connection.cancel()
            throw HostwrightTunnelSocketError.connectionFailed
        }
        return connection
    }
}

final class HostwrightTunnelLocalForwarder:
    @unchecked Sendable
{
    private let maximumConnections: Int

    private let connect:
        @Sendable () throws -> HostwrightServiceTunnelConnection
    private let listener: NWListener
    private let queue = DispatchQueue(
        label: "dev.hostwright.service-tunnel.local-forwarder",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private let lock = NSLock()
    private var stopped = false
    private var initialTunnel:
        HostwrightServiceTunnelConnection?
    private var pending: [ObjectIdentifier: NetworkHelperTLSConnection] = [:]
    private var active:
        [ObjectIdentifier: (
            local: NetworkHelperTLSConnection,
            tunnel: HostwrightServiceTunnelConnection
        )] = [:]

    init(
        initialTunnel: HostwrightServiceTunnelConnection,
        endpoint: HostwrightTunnelEndpoint,
        maximumConnections: Int = NetworkHelperTunnelExecution.defaultMaximumConnections,
        connect: @escaping @Sendable () throws ->
            HostwrightServiceTunnelConnection
    ) throws {
        guard (1...NetworkHelperTunnelExecution.connectionLimit).contains(maximumConnections),
              let port = NWEndpoint.Port(
            rawValue: UInt16(endpoint.port)
        ) else {
            throw HostwrightTunnelSocketError.connectionFailed
        }
        self.initialTunnel = initialTunnel
        self.maximumConnections = maximumConnections
        self.connect = connect
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(
            host: NWEndpoint.Host(endpoint.host),
            port: port
        )
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] raw in
            self?.accept(raw)
        }
    }

    func start(
        deadlineUnixMilliseconds: Int64
    ) throws {
        let completed = DispatchSemaphore(value: 0)
        let ready = NetworkHelperLockedValue<Bool?>(nil)
        listener.stateUpdateHandler = { state in
            let result: Bool?
            switch state {
            case .ready: result = true
            case .failed, .cancelled: result = false
            case .setup, .waiting: result = nil
            @unknown default: result = false
            }
            guard let result else { return }
            let first = ready.update {
                guard $0 == nil else { return false }
                $0 = result
                return true
            }
            if first { completed.signal() }
        }
        listener.start(queue: queue)
        let remaining = deadlineUnixMilliseconds
            - HostwrightServiceTunnelConnection
                .nowMilliseconds()
        guard remaining > 0,
              completed.wait(
                timeout: .now()
                    + .milliseconds(Int(remaining))
              ) == .success,
              ready.read() == true else {
            stop()
            throw HostwrightTunnelSocketError.connectionFailed
        }
    }

    func stop() {
        let snapshot = lock.withLock {
            stopped = true
            let values = (initialTunnel, Array(pending.values), Array(active.values))
            initialTunnel = nil
            pending.removeAll()
            active.removeAll()
            return values
        }
        listener.cancel()
        snapshot.0?.cancel()
        snapshot.1.forEach { $0.cancel() }
        snapshot.2.forEach {
            $0.local.cancel()
            $0.tunnel.cancel()
        }
    }

    private func accept(_ raw: NWConnection) {
        let local = NetworkHelperTLSConnection(
            connection: raw,
            label: "service-tunnel-local-client"
        )
        let identifier = ObjectIdentifier(local)
        let reserved = lock.withLock {
            guard !stopped, active.count + pending.count < maximumConnections else {
                return false
            }
            pending[identifier] = local
            return true
        }
        guard reserved else {
            local.cancel()
            return
        }
        queue.async { [weak self] in
            guard let self else {
                local.cancel()
                return
            }
            guard local.start(timeoutMilliseconds: 5_000)
            else {
                _ = lock.withLock { pending.removeValue(forKey: identifier) }
                local.cancel()
                return
            }
            let tunnel: HostwrightServiceTunnelConnection
            do {
                let initial = try lock.withLock {
                    guard !stopped else { throw HostwrightTunnelSocketError.cancelled }
                    let tunnel = initialTunnel
                    initialTunnel = nil
                    return tunnel
                }
                tunnel = try initial ?? connect()
            } catch {
                _ = lock.withLock { pending.removeValue(forKey: identifier) }
                local.cancel()
                return
            }
            let admitted = lock.withLock {
                guard pending.removeValue(forKey: identifier) != nil, !stopped else { return false }
                active[identifier] = (local, tunnel)
                return true
            }
            guard admitted else {
                local.cancel()
                tunnel.cancel()
                return
            }
            HostwrightTunnelForwarding(socket: local, tunnel: tunnel).start(on: queue) { [weak self] in
                _ = self?.lock.withLock { self?.active.removeValue(forKey: identifier) }
            }
        }
    }
}

private struct HostwrightTunnelForwarding: Sendable {
    private static let writeTimeoutMilliseconds: Int64 = 30_000
    private static let channel = 1

    let socket: NetworkHelperTLSConnection
    let tunnel: HostwrightServiceTunnelConnection

    func start(on queue: DispatchQueue, onFinish: @escaping @Sendable () -> Void) {
        let group = DispatchGroup()
        queue.async(group: group) {
            do {
                try copySocketToTunnel()
            } catch {
                cancel()
            }
        }
        queue.async(group: group) {
            do {
                try copyTunnelToSocket()
            } catch {
                cancel()
            }
        }
        group.notify(queue: queue) {
            socket.cancel(gracefully: true)
            tunnel.cancel(gracefully: true)
            onFinish()
        }
    }

    private func copySocketToTunnel() throws {
        while true {
            switch socket.read(maximumLength: HostwrightTunnelFrame.maximumPayloadBytes) {
            case .data(let data):
                guard !data.isEmpty else { continue }
                try tunnel.send(channel: Self.channel, payload: data, deadlineUnixMilliseconds: deadline())
            case .end:
                try tunnel.finishSending(deadlineUnixMilliseconds: deadline())
                return
            case .failed:
                throw HostwrightTunnelSocketError.connectionFailed
            }
        }
    }

    private func copyTunnelToSocket() throws {
        while let frame = try tunnel.receive(drainAsEnd: false) {
            guard frame.channel == Self.channel,
                  socket.send(frame.payload, timeoutMilliseconds: Self.writeTimeoutMilliseconds) else {
                throw HostwrightTunnelSocketError.connectionFailed
            }
        }
        guard socket.finishSending(timeoutMilliseconds: Self.writeTimeoutMilliseconds) else {
            throw HostwrightTunnelSocketError.connectionFailed
        }
    }

    private func cancel() {
        socket.cancel()
        tunnel.cancel()
    }

    private func deadline() -> Int64 {
        HostwrightServiceTunnelConnection.nowMilliseconds() + Self.writeTimeoutMilliseconds
    }
}
