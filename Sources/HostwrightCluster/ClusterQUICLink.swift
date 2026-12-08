import Foundation
import HostwrightState
import Network
import Synchronization

public enum ClusterLinkStreamPriority: UInt8, Sendable {
    case control = 1
    case bulk = 2
}

public enum ClusterQUICLinkError: Error, Equatable, Sendable {
    case invalidEndpoint
    case invalidRole
    case timedOut
    case closed
    case invalidNegotiation
    case streamLimit
    case invalidChunkSize
    case streamBusy
    case unexpectedRead
}

/// A TLS-authenticated QUIC connection. Application session authorization must happen on this link.
public final class ClusterQUICLink: Sendable {
    public let authenticatedPeer: ClusterLinkTLSPeer
    let tracesHandshake: Bool
    public let inboundStreams: AsyncStream<ClusterQUICStream>

    fileprivate static let maximumStreamsPerPeer = 4
    static let maximumNativeStreamsPerPeer = maximumStreamsPerPeer + 1
    private let connection: QUICGroup
    let acknowledgedOperationSelectors = Mutex(Set<ClusterOperationSelector>())

    fileprivate init(connection: QUICGroup, observation: EnrolledTLSObservation) {
        self.connection = connection
        authenticatedPeer = observation.peer
        tracesHandshake = observation.tracesHandshake
        self.inboundStreams = connection.streams
    }

    public static func connect(
        host: NWEndpoint.Host,
        port: UInt16,
        adapter: ClusterNodeAgentTransportSecurityAdapter,
        handshakeTimeout: Duration = .seconds(10)
    ) async throws -> ClusterQUICLink {
        try await connect(host: host, port: port, adapter: adapter, handshakeTimeout: handshakeTimeout, traceHandshake: true)
    }

    static func connect(
        host: NWEndpoint.Host, port: UInt16, adapter: ClusterNodeAgentTransportSecurityAdapter,
        handshakeTimeout: Duration = .seconds(10), traceHandshake: Bool
    ) async throws -> ClusterQUICLink {
        guard adapter.side == .client else { throw ClusterQUICLinkError.invalidRole }
        let (connection, observation) = try await connectQUIC(
            host: host, port: port, tls: enrolledTLS(adapter, traceHandshake: traceHandshake),
            handshakeTimeout: handshakeTimeout
        )
        return ClusterQUICLink(connection: connection, observation: observation)
    }

    public func openStream(priority: ClusterLinkStreamPriority = .control) async throws -> ClusterQUICStream {
        try await connection.openStream(priority: priority)
    }

    public func cancel() {
        connection.cancel()
    }

    func beginApplicationMeasurements() { connection.activeStreams.beginMeasurements() }
    func applicationMeasurement() -> QUICActiveStreams.Measurement? { connection.activeStreams.measurement() }
    func endApplicationMeasurements() -> UInt64? { connection.activeStreams.endMeasurements() }
    var isActive: Bool { connection.isActive }
    package func cancelCurrentStreams() { connection.cancelCurrentStreams() }
    package func waitForShutdown() async { await connection.waitForShutdown() }

    deinit { connection.cancel() }
}

public final class ClusterQUICListener: Sendable {
    public var links: AsyncStream<ClusterQUICLink> { listener.links }

    private let listener: QUICListener<ClusterQUICLink>

    private init(listener: QUICListener<ClusterQUICLink>) {
        self.listener = listener
    }

    public static func listen(
        policy: ClusterNodeListenerPolicy,
        adapter: ClusterNodeAgentTransportSecurityAdapter
    ) async throws -> ClusterQUICListener {
        guard let port = NWEndpoint.Port(rawValue: policy.port) else { throw ClusterQUICLinkError.invalidEndpoint }
        return try await start(policy: policy, adapter: adapter, bindPort: port).listener
    }

    package static func listenLoopbackForTests(
        adapter: ClusterNodeAgentTransportSecurityAdapter, allowedPeerCIDRs: [String] = ["127.0.0.1/32"],
        traceHandshake: Bool = true
    ) async throws -> (listener: ClusterQUICListener, port: UInt16) {
        let policy = try ClusterNodeListenerPolicy(
            interface: "lo0", address: "127.0.0.1", port: 1, allowedPeerCIDRs: allowedPeerCIDRs
        )
        return try await start(policy: policy, adapter: adapter, bindPort: .any, traceHandshake: traceHandshake)
    }

    private static func start(
        policy: ClusterNodeListenerPolicy,
        adapter: ClusterNodeAgentTransportSecurityAdapter,
        bindPort: NWEndpoint.Port, traceHandshake: Bool = true
    ) async throws -> (listener: ClusterQUICListener, port: UInt16) {
        guard adapter.side == .server else { throw ClusterQUICLinkError.invalidRole }
        let (listener, port) = try await QUICListener.start(
            policy: policy, bindPort: bindPort, tls: enrolledTLS(adapter, traceHandshake: traceHandshake)
        ) { connection, observation in
            ClusterQUICLink(connection: connection, observation: observation)
        }
        return (ClusterQUICListener(listener: listener), port)
    }

    public func cancel() { listener.cancel() }

    package func shutdown() async { await listener.shutdown() }
}

/// A join-only link cannot be used as an enrolled node link.
final class ClusterEnrollmentQUICLink: Sendable {
    enum Peer: Sendable {
        case control(ClusterCertificatePeer)
        case worker(ClusterEnrollmentTransientWorkerPeer)
    }

    let invitation: ClusterEnrollmentInvitation
    let peer: Peer
    let channelBinding: Data
    let receiptOnly: Bool
    let tracesHandshake: Bool
    private let connection: QUICGroup
    private let exchangedStream = Mutex(false)

    fileprivate init(connection: QUICGroup, invitation: ClusterEnrollmentInvitation, observation: EnrollmentTLSObservation) {
        self.connection = connection
        self.invitation = invitation
        receiptOnly = observation.receiptOnly
        peer = observation.peer
        channelBinding = observation.channelBinding
        tracesHandshake = observation.tracesHandshake
    }

    func wireOperation() throws -> UUID? {
        try tracesHandshake ? ClusterEnrollmentQUICExchange.enrollmentOperation(for: invitation) : nil
    }

    static func connect(
        invitation: ClusterEnrollmentInvitation, controlIdentity: ClusterCertificateIdentityHandle,
        handshakeTimeout: Duration, receiptOnly: Bool = false, traceHandshake: Bool = true
    ) async throws -> ClusterEnrollmentQUICLink {
        let endpoint = try ClusterEnrollmentAddress(invitation.nodeAddress)
        let tls = QUICEnrollmentTLS(invitation: invitation, identity: .control(controlIdentity), receiptOnly: receiptOnly,
                                    traceHandshake: traceHandshake)
        let (connection, observation) = try await connectQUIC(
            host: NWEndpoint.Host(endpoint.host), port: endpoint.port, tls: try tls.profile(), handshakeTimeout: handshakeTimeout
        )
        return ClusterEnrollmentQUICLink(connection: connection, invitation: invitation, observation: observation)
    }

    func openWorkerStream() async throws -> ClusterQUICStream {
        guard case .control = peer else { throw ClusterQUICLinkError.invalidRole }
        try reserveExchange()
        return try await connection.openStream(priority: .control)
    }

    func acceptWorkerStream() async throws -> ClusterQUICStream {
        guard case .worker = peer else { throw ClusterQUICLinkError.invalidRole }
        try reserveExchange()
        var incoming = connection.streams.makeAsyncIterator()
        guard let stream = await incoming.next() else { throw ClusterQUICLinkError.closed }
        return stream
    }

    private func reserveExchange() throws {
        try exchangedStream.withLock { exchanged in
            guard !exchanged else { throw ClusterQUICLinkError.streamLimit }
            exchanged = true
        }
    }

    func cancel() { connection.cancel() }
    func waitForShutdown() async { await connection.waitForShutdown() }

    deinit { connection.cancel() }
}

final class ClusterEnrollmentQUICListener: Sendable {
    var links: AsyncStream<ClusterEnrollmentQUICLink> { listener.links }
    private let listener: QUICListener<ClusterEnrollmentQUICLink>

    private init(listener: QUICListener<ClusterEnrollmentQUICLink>) {
        self.listener = listener
    }

    static func listen(
        policy: ClusterNodeListenerPolicy, invitation: ClusterEnrollmentInvitation, receiptOnly: Bool = false,
        traceHandshake: Bool = true
    ) async throws -> ClusterEnrollmentQUICListener {
        let endpoint = try ClusterEnrollmentAddress(invitation.nodeAddress)
        guard endpoint.port == policy.port, let port = NWEndpoint.Port(rawValue: policy.port) else {
            throw ClusterQUICLinkError.invalidEndpoint
        }
        let identity = try ClusterEnrollmentTLSIdentity.prepare(for: invitation, receiptOnly: receiptOnly)
        let tls = QUICEnrollmentTLS(invitation: invitation, identity: .worker(identity), receiptOnly: receiptOnly,
                                    traceHandshake: traceHandshake)
        let (listener, _) = try await QUICListener.start(policy: policy, bindPort: port, tls: try tls.profile()) { connection, observation in
            ClusterEnrollmentQUICLink(connection: connection, invitation: invitation, observation: observation)
        }
        return ClusterEnrollmentQUICListener(listener: listener)
    }

    func shutdown() async { await listener.shutdown() }
}

private final class QUICListener<Link: Sendable>: Sendable {
    let links: AsyncStream<Link>
    private let listener: Mutex<NWListener?>
    private let admission: ClusterNodeListenerAdmission
    private let nativeClosure: QUICClosure
    private let acceptedGroups: QUICAcceptedGroups

    private init(
        listener: NWListener, admission: ClusterNodeListenerAdmission, links: AsyncStream<Link>,
        nativeClosure: QUICClosure, acceptedGroups: QUICAcceptedGroups
    ) {
        self.listener = Mutex(listener)
        self.admission = admission
        self.links = links
        self.nativeClosure = nativeClosure
        self.acceptedGroups = acceptedGroups
    }

    static func start<Peer: Sendable>(
        policy: ClusterNodeListenerPolicy,
        bindPort: NWEndpoint.Port,
        tls: QUICTLSProfile<Peer>,
        makeLink: @escaping @Sendable (QUICGroup, Peer) -> Link
    ) async throws -> (listener: QUICListener<Link>, port: UInt16) {
        let bind = try policy.resolvedBindInterface()
        let queue = DispatchQueue(label: "dev.hostwright.cluster.quic.worker")
        let parameters = try quicParameters(tls: tls, queue: queue, idleSeconds: Int(policy.idleTimeout.components.seconds))
        let host = NWEndpoint.Host("\(bind.address)%\(bind.interfaceName)")
        guard let interface = host.interface, interface.name == bind.interfaceName else {
            throw ClusterNodeListenerError.interfaceUnavailable
        }
        parameters.requiredLocalEndpoint = .hostPort(host: host, port: bindPort)
        parameters.requiredInterface = interface
        parameters.acceptLocalOnly = bind.isLoopback
        parameters.allowLocalEndpointReuse = false
        let listener = try NWListener(using: parameters)
        let admission = ClusterNodeListenerAdmission(policy: policy)
        let nativeClosure = QUICClosure()
        let acceptedGroups = QUICAcceptedGroups(limit: policy.maximumConnections)
        let pending = QUICSlots(limit: policy.maximumPendingHandshakes)
        let (links, incoming) = AsyncStream.makeStream(
            of: Link.self, bufferingPolicy: .bufferingOldest(policy.maximumConnections)
        )
        incoming.onTermination = { [weak listener, weak acceptedGroups] _ in
            acceptedGroups?.cancel()
            nativeClosure.cancel { listener?.cancel() }
            Task { await admission.shutdown() }
        }
        listener.newConnectionGroupHandler = { group in
            guard let peerAddress = quicPeerAddress(group), let reservation = pending.acquire() else {
                group.cancel()
                return
            }
            Task {
                defer { reservation.release() }
                do {
                    let id = try await admission.acceptConnection(peerAddress: peerAddress) { group.cancel() }
                    let connection = QUICGroup(
                        group: group, queue: queue, side: .server,
                        activity: { try await admission.recordActivity(id) },
                        closed: { Task { await admission.closed(id) } },
                        terminal: { [weak acceptedGroups] in acceptedGroups?.remove(id) }
                    )
                    let readiness: QUICReadiness
                    do { readiness = try acceptedGroups.start(connection, id: id) }
                    catch {
                        await admission.closed(id)
                        throw error
                    }
                    let peer = try await connection.authenticate(tls: tls, readiness: readiness, timeout: policy.handshakeTimeout)
                    try await admission.authenticated(id)
                    let link = makeLink(connection, peer)
                    if case .enqueued = incoming.yield(link) { return }
                    connection.cancel()
                } catch {
                    group.cancel()
                }
            }
        }

        let ready = QUICReadiness()
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: ready.succeed()
            case .failed(let error):
                ready.fail(error)
                incoming.finish()
            case .cancelled:
                ready.fail(ClusterQUICLinkError.closed)
                incoming.finish()
                nativeClosure.signal()
            default: break
            }
        }
        listener.start(queue: queue)
        do {
            try await ready.wait(timeout: policy.handshakeTimeout)
            guard let port = listener.port?.rawValue, port > 0 else { throw ClusterQUICLinkError.invalidEndpoint }
            return (
                QUICListener(listener: listener, admission: admission, links: links,
                             nativeClosure: nativeClosure, acceptedGroups: acceptedGroups),
                port
            )
        } catch {
            acceptedGroups.cancel()
            nativeClosure.cancel { listener.cancel() }
            await admission.shutdown()
            async let drained: Void = acceptedGroups.drainForPortRelease()
            await nativeClosure.waitForPortRelease()
            _ = await drained
            throw error
        }
    }

    func cancel() {
        acceptedGroups.cancel()
        nativeClosure.cancel { listener.withLock { $0 }?.cancel() }
        let admission = self.admission
        Task { await admission.shutdown() }
    }

    func shutdown() async {
        cancel()
        await admission.shutdown()
        defer { listener.withLock { $0 = nil } }
        async let drained: Void = acceptedGroups.drainForPortRelease()
        await nativeClosure.waitForPortRelease()
        await drained
    }

    deinit { cancel() }
}

final class QUICGroup: Sendable {
    let streams: AsyncStream<ClusterQUICStream>

    private let incoming: AsyncStream<ClusterQUICStream>.Continuation
    private let native: Mutex<NWConnectionGroup?>
    private let queue: DispatchQueue
    private let outbound = QUICSlots(limit: ClusterQUICLink.maximumStreamsPerPeer)
    private let nativeClosure = QUICClosure()
    let activeStreams = QUICActiveStreams()
    private let activity: @Sendable () async throws -> Void
    private let closed: @Sendable () -> Void
    private let terminal: @Sendable () -> Void

    init(
        group: NWConnectionGroup,
        queue: DispatchQueue,
        side: ClusterNodeAgentTransportSecuritySide,
        activity: @escaping @Sendable () async throws -> Void = {},
        closed: @escaping @Sendable () -> Void = {},
        terminal: @escaping @Sendable () -> Void = {}
    ) {
        self.native = Mutex(group)
        self.queue = queue
        self.activity = activity
        self.closed = closed
        self.terminal = terminal
        let limit = ClusterQUICLink.maximumStreamsPerPeer
        let incomingStreamBits: UInt64 = side == .client ? 1 : 0
        let pending = QUICSlots(limit: ClusterQUICLink.maximumNativeStreamsPerPeer)
        let inbound = QUICSlots(limit: limit)
        // QUIC MAX_STREAMS is cumulative, while admission slots cap concurrency.
        let advertised = Mutex(ClusterQUICLink.maximumNativeStreamsPerPeer)
        let returnPeerCredit: @Sendable () -> Void = { [weak group] in
            guard let group else { return }
            queue.async {
                guard group.state == .ready,
                      let metadata = group.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata else { return }
                advertised.withLock { limit in
                    guard limit < Int.max else { return }
                    limit += 1
                    if metadata.localMaxStreamsBidirectional < limit { metadata.localMaxStreamsBidirectional = limit }
                }
            }
        }
        (streams, incoming) = AsyncStream.makeStream(of: ClusterQUICStream.self, bufferingPolicy: .bufferingOldest(limit))
        let incoming = self.incoming
        let activeStreams = self.activeStreams
        group.newConnectionHandler = { connection in
            guard let slot = pending.acquire() else {
                connection.cancel()
                return
            }
            let ready = QUICReadiness()
            let peerCredit = QUICPeerStreamCredit(incomingStreamBits: incomingStreamBits, onRetire: returnPeerCredit)
            let stream = Self.startStream(connection, slot: slot, queue: queue, activity: activity, ready: ready,
                                          activeStreams: activeStreams, peerCredit: peerCredit)
            Task {
                // Network.framework can deliver a placeholder that stays in preparing.
                // Pending slots bound readiness waiters. Only a ready stream has an open-marker deadline.
                let priority: ClusterLinkStreamPriority
                do {
                    try await ready.wait()
                    guard let quic = connection.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata,
                          quic.streamIdentifier & 3 == incomingStreamBits else {
                        throw ClusterQUICLinkError.invalidNegotiation
                    }
                    priority = try await withQUICTimeout(.seconds(10)) {
                        try await stream.receiveOpenMarker()
                    }
                } catch {
                    stream.cancel()
                    return
                }
                guard let admitted = inbound.acquire(priority: priority), slot.transfer(to: admitted), stream.admit() else {
                    stream.cancel()
                    return
                }
                if case .enqueued = incoming.yield(stream) { return }
                stream.cancel()
            }
        }
    }

    func start() -> QUICReadiness {
        let ready = QUICReadiness()
        guard let group = native.withLock({ $0 }) else {
            ready.fail(ClusterQUICLinkError.closed)
            return ready
        }
        group.stateUpdateHandler = { [weak self, ready] state in
            switch state {
            case .ready: ready.succeed()
            case .failed(let error):
                self?.finish()
                ready.fail(error)
            case .cancelled:
                self?.finish()
                ready.fail(ClusterQUICLinkError.closed)
            default: break
            }
        }
        group.start(queue: queue)
        return ready
    }

    private func finish() {
        native.withLock { $0 = nil }
        activeStreams.close()
        incoming.finish()
        closed()
        nativeClosure.signal()
        terminal()
    }

    func authenticate<Peer: Sendable>(tls: QUICTLSProfile<Peer>, readiness: QUICReadiness, timeout: Duration) async throws -> Peer {
        do {
            try await readiness.wait(timeout: timeout)
            guard let group = native.withLock({ $0 }),
                  let metadata = group.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata,
                  let protocolName = metadata.negotiatedALPN, tls.applicationProtocols.contains(protocolName),
                  metadata.remoteMaxStreamsUnidirectional == 0,
                  metadata.remoteMaxStreamsBidirectional > 0 else {
                throw ClusterQUICLinkError.invalidNegotiation
            }
            let peer = try tls.authenticate(metadata.securityProtocolMetadata, protocolName)
            metadata.keepAlive = .seconds(max(1, min(20, metadata.remoteIdleTimeout / 3_000)))
            return peer
        } catch {
            cancel()
            throw error
        }
    }

    func openStream(priority: ClusterLinkStreamPriority) async throws -> ClusterQUICStream {
        guard let group = native.withLock({ $0 }), group.state == .ready else { throw ClusterQUICLinkError.closed }
        guard let slot = outbound.acquire(priority: priority) else { throw ClusterQUICLinkError.streamLimit }
        guard let connection = NWConnection(from: group) else {
            slot.release()
            throw ClusterQUICLinkError.streamLimit
        }
        let ready = QUICReadiness()
        let stream = Self.startStream(connection, slot: slot, queue: queue, activity: activity, ready: ready, activeStreams: activeStreams)
        do {
            try await withQUICTimeout(.seconds(10)) {
                try await ready.wait()
                try await stream.sendOpenMarker(priority)
            }
            return stream
        } catch {
            stream.cancel()
            throw error
        }
    }

    func cancel() {
        nativeClosure.cancel {
            activeStreams.close()
            native.withLock { $0 }?.cancel()
            incoming.finish()
            closed()
        }
    }

    var isActive: Bool { !nativeClosure.isClosing && native.withLock { $0?.state == .ready } }
    func cancelCurrentStreams() { activeStreams.cancelCurrent() }

    func waitForShutdown() async { await nativeClosure.wait() }

    func waitForPortRelease() async { await nativeClosure.waitForPortRelease() }

    private static func startStream(
        _ connection: NWConnection,
        slot: QUICSlot,
        queue: DispatchQueue,
        activity: @escaping @Sendable () async throws -> Void,
        ready: QUICReadiness? = nil,
        activeStreams: QUICActiveStreams,
        peerCredit: QUICPeerStreamCredit? = nil
    ) -> ClusterQUICStream {
        let id = UUID()
        let stream = ClusterQUICStream(
            connection: connection, slot: slot, activity: activity, peerCredit: peerCredit,
            registration: .init(id: id, streams: activeStreams)
        )
        connection.stateUpdateHandler = { [weak connection, weak stream] state in
            switch state {
            case .ready:
                if let peerCredit, let metadata = connection?.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata {
                    peerCredit.observe(streamID: metadata.streamIdentifier)
                }
                ready?.succeed()
            case .failed(let error):
                ready?.fail(error)
                stream?.nativeDidTerminate()
                peerCredit?.retire()
            case .cancelled:
                ready?.fail(ClusterQUICLinkError.closed)
                stream?.nativeDidTerminate()
                peerCredit?.retire()
            default: break
            }
        }
        guard activeStreams.insert(id, cancel: { [weak stream] in
            ready?.fail(ClusterQUICLinkError.closed)
            stream?.cancel()
        }) else {
            ready?.fail(ClusterQUICLinkError.closed)
            stream.cancel()
            return stream
        }
        connection.start(queue: queue)
        return stream
    }
}

private func connectQUIC<Peer: Sendable>(
    host: NWEndpoint.Host, port: UInt16, tls: QUICTLSProfile<Peer>, handshakeTimeout: Duration
) async throws -> (QUICGroup, Peer) {
    guard port > 0, let port = NWEndpoint.Port(rawValue: port),
          handshakeTimeout > .zero, handshakeTimeout <= .seconds(60) else {
        throw ClusterQUICLinkError.invalidEndpoint
    }
    let queue = DispatchQueue(label: "dev.hostwright.cluster.quic.control")
    let group = NWConnectionGroup(
        with: NWMultiplexGroup(to: .hostPort(host: host, port: port)),
        using: try quicParameters(tls: tls, queue: queue, idleSeconds: 90)
    )
    let connection = QUICGroup(group: group, queue: queue, side: .client)
    let readiness = connection.start()
    let peer = try await connection.authenticate(tls: tls, readiness: readiness, timeout: handshakeTimeout)
    return (connection, peer)
}
