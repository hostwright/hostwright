import Darwin
import Foundation
import HostwrightNetworking

public enum ClusterNodeListenerError: Error, Equatable, Sendable {
    case invalidConfiguration, interfaceUnavailable, addressDenied, rateLimited, capacityExceeded, handshakeExpired, staleConnection
}

public struct ClusterNodeListenerPolicy: Equatable, Sendable {
    public let interface: String
    public let address: String
    public let port: UInt16
    public let allowedPeerCIDRs: [String]
    public let handshakeTimeout: Duration
    public let idleTimeout: Duration
    public let maximumConnections: Int
    public let maximumPendingHandshakes: Int
    public let handshakesPerMinutePerAddress: Int

    public init(
        interface: String, address: String, port: UInt16, allowedPeerCIDRs: [String],
        handshakeTimeoutSeconds: Int = 10, idleTimeoutSeconds: Int = 90,
        maximumConnections: Int = 128, maximumPendingHandshakes: Int = 16, handshakesPerMinutePerAddress: Int = 30
    ) throws {
        guard NetworkExposurePolicyValidation.isValidInterfaceSelector(interface),
              let address = Self.normalized(address), address != "0.0.0.0", address != "::", port > 0,
              (1...64).contains(allowedPeerCIDRs.count), Set(allowedPeerCIDRs).count == allowedPeerCIDRs.count,
              allowedPeerCIDRs.allSatisfy({ NetworkExposurePolicyValidation.canonicalCIDR($0) == $0 }),
              (1...60).contains(handshakeTimeoutSeconds), (10...3_600).contains(idleTimeoutSeconds),
              (1...512).contains(maximumConnections), (1...maximumConnections).contains(maximumPendingHandshakes),
              (1...600).contains(handshakesPerMinutePerAddress) else { throw ClusterNodeListenerError.invalidConfiguration }
        self.interface = interface
        self.address = address
        self.port = port
        self.allowedPeerCIDRs = allowedPeerCIDRs.sorted()
        self.handshakeTimeout = .seconds(handshakeTimeoutSeconds)
        self.idleTimeout = .seconds(idleTimeoutSeconds)
        self.maximumConnections = maximumConnections
        self.maximumPendingHandshakes = maximumPendingHandshakes
        self.handshakesPerMinutePerAddress = handshakesPerMinutePerAddress
    }

    public func resolvedBindInterface() throws -> NetworkHostInterfaceAddress {
        guard let binding = try NetworkHostInterfaceInventory.currentAddresses().first(where: {
            $0.interfaceName == interface && Self.normalized($0.address) == address
        }) else { throw ClusterNodeListenerError.interfaceUnavailable }
        return binding
    }

    fileprivate func admittedAddress(_ peer: String) throws -> String {
        guard let normalized = Self.normalized(peer), allowedPeerCIDRs.contains(where: {
            NetworkExposurePolicyValidation.contains(address: normalized, in: $0)
        }) else { throw ClusterNodeListenerError.addressDenied }
        return normalized
    }

    private static func normalized(_ value: String) -> String? {
        guard (1...45).contains(value.utf8.count), value.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
        if let ipv4 = NetworkExposurePolicyValidation.canonicalCIDR(value + "/32"), !ipv4.contains(":") {
            return String(ipv4.dropLast(3))
        }
        var raw = in6_addr()
        guard value.withCString({ inet_pton(AF_INET6, $0, &raw) }) == 1 else { return nil }
        let bytes = withUnsafeBytes(of: raw, Array.init)
        if bytes.prefix(12).elementsEqual([0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 255, 255]) {
            return bytes.suffix(4).map(String.init).joined(separator: ".")
        }
        return NetworkExposurePolicyValidation.canonicalCIDR(value + "/128").map { String($0.dropLast(4)) }
    }
}

public actor ClusterNodeListenerAdmission {
    private struct Window {
        let started: ContinuousClock.Instant
        var connections: Int
    }

    private enum Phase {
        case handshake(deadline: ContinuousClock.Instant)
        case active(deadline: ContinuousClock.Instant)

        var deadline: ContinuousClock.Instant {
            switch self {
            case .handshake(let deadline), .active(let deadline): deadline
            }
        }
    }

    private struct Connection {
        var phase: Phase
        let cancel: (@Sendable () -> Void)?
        var timeout: Task<Void, Never>?
    }

    public let policy: ClusterNodeListenerPolicy
    private var addresses: [String: Window] = [:]
    private var nextAddressSweep: ContinuousClock.Instant?
    private var connections: [UUID: Connection] = [:]
    private var pendingHandshakes = 0
    private var stopped = false
    private static let trackedAddressLimit = 2_048

    public init(policy: ClusterNodeListenerPolicy) { self.policy = policy }

    public func beginHandshake(peerAddress: String, now: ContinuousClock.Instant = .now) throws -> UUID {
        try admit(peerAddress: peerAddress, cancel: nil, now: now)
    }

    public func acceptConnection(peerAddress: String, cancel: @escaping @Sendable () -> Void) throws -> UUID {
        do {
            return try admit(peerAddress: peerAddress, cancel: cancel, now: .now)
        } catch {
            cancel()
            throw error
        }
    }

    private func admit(
        peerAddress: String, cancel: (@Sendable () -> Void)?, now: ContinuousClock.Instant
    ) throws -> UUID {
        guard !stopped else { throw ClusterNodeListenerError.staleConnection }
        let address = try policy.admittedAddress(peerAddress)
        guard connections.count < policy.maximumConnections, pendingHandshakes < policy.maximumPendingHandshakes else {
            throw ClusterNodeListenerError.capacityExceeded
        }
        if nextAddressSweep.map({ now >= $0 }) ?? true {
            addresses = addresses.filter { $0.value.started.duration(to: now) < .seconds(60) }
            nextAddressSweep = now.advanced(by: .seconds(1))
        }
        guard addresses[address] != nil || addresses.count < Self.trackedAddressLimit else {
            throw ClusterNodeListenerError.rateLimited
        }
        var window = addresses[address].flatMap { $0.started.duration(to: now) < .seconds(60) ? $0 : nil }
            ?? Window(started: now, connections: 0)
        guard window.connections < policy.handshakesPerMinutePerAddress else { throw ClusterNodeListenerError.rateLimited }
        window.connections += 1
        addresses[address] = window
        let id = UUID()
        let deadline = now.advanced(by: policy.handshakeTimeout)
        pendingHandshakes += 1
        connections[id] = Connection(phase: .handshake(deadline: deadline), cancel: cancel)
        if cancel != nil { beginTimeout(for: id, deadline: deadline) }
        return id
    }

    public func authenticated(_ id: UUID, now: ContinuousClock.Instant = .now) throws {
        guard case .handshake(let deadline)? = connections[id]?.phase else { throw ClusterNodeListenerError.staleConnection }
        guard now < deadline else {
            if connections[id]?.cancel != nil { remove(id)?.cancel?() }
            throw ClusterNodeListenerError.handshakeExpired
        }
        pendingHandshakes -= 1
        let idleDeadline = now.advanced(by: policy.idleTimeout)
        connections[id]?.phase = .active(deadline: idleDeadline)
        if idleDeadline < deadline, connections[id]?.cancel != nil { beginTimeout(for: id, deadline: idleDeadline) }
    }

    public func recordActivity(_ id: UUID, now: ContinuousClock.Instant = .now) throws {
        guard case .active(let deadline)? = connections[id]?.phase, now < deadline else {
            throw ClusterNodeListenerError.staleConnection
        }
        connections[id]?.phase = .active(deadline: max(deadline, now.advanced(by: policy.idleTimeout)))
    }

    public func expiredConnections(now: ContinuousClock.Instant = .now) -> [UUID] {
        connections.filter { $0.value.phase.deadline <= now }.keys.sorted { $0.uuidString < $1.uuidString }
    }

    public func closed(_ id: UUID) {
        _ = remove(id)
    }

    public func shutdown() {
        stopped = true
        for id in Array(connections.keys) { remove(id)?.cancel?() }
    }

    private func remove(_ id: UUID) -> Connection? {
        guard let connection = connections.removeValue(forKey: id) else { return nil }
        if case .handshake = connection.phase { pendingHandshakes -= 1 }
        connection.timeout?.cancel()
        return connection
    }

    private func beginTimeout(for id: UUID, deadline: ContinuousClock.Instant) {
        connections[id]?.timeout?.cancel()
        connections[id]?.timeout = Task { [weak self] in
            var deadline = deadline
            while !Task.isCancelled {
                do { try await ContinuousClock().sleep(until: deadline) }
                catch { return }
                guard let next = await self?.nextDeadline(for: id) else { return }
                deadline = next
            }
        }
    }

    private func nextDeadline(for id: UUID) -> ContinuousClock.Instant? {
        guard !Task.isCancelled, let deadline = connections[id]?.phase.deadline else { return nil }
        if ContinuousClock.now < deadline { return deadline }
        remove(id)?.cancel?()
        return nil
    }
}
