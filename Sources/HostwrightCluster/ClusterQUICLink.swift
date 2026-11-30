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
    public let inboundStreams: AsyncStream<ClusterQUICStream>

    fileprivate static let maximumStreamsPerPeer = 4
    fileprivate static let maximumNativeStreamsPerPeer = maximumStreamsPerPeer + 1
    private let connection: QUICGroup

    fileprivate init(connection: QUICGroup, authenticatedPeer: ClusterLinkTLSPeer) {
        self.connection = connection
        self.authenticatedPeer = authenticatedPeer
        self.inboundStreams = connection.streams
    }

    public static func connect(
        host: NWEndpoint.Host,
        port: UInt16,
        adapter: ClusterNodeAgentTransportSecurityAdapter,
        handshakeTimeout: Duration = .seconds(10)
    ) async throws -> ClusterQUICLink {
        guard adapter.side == .client else { throw ClusterQUICLinkError.invalidRole }
        let (connection, peer) = try await connectQUIC(
            host: host, port: port, tls: enrolledTLS(adapter),
            handshakeTimeout: handshakeTimeout
        )
        return ClusterQUICLink(connection: connection, authenticatedPeer: peer)
    }

    public func openStream(priority: ClusterLinkStreamPriority = .control) async throws -> ClusterQUICStream {
        try await connection.openStream(priority: priority)
    }

    public func cancel() {
        connection.cancel()
    }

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
        adapter: ClusterNodeAgentTransportSecurityAdapter, allowedPeerCIDRs: [String] = ["127.0.0.1/32"]
    ) async throws -> (listener: ClusterQUICListener, port: UInt16) {
        let policy = try ClusterNodeListenerPolicy(
            interface: "lo0", address: "127.0.0.1", port: 1, allowedPeerCIDRs: allowedPeerCIDRs
        )
        return try await start(policy: policy, adapter: adapter, bindPort: .any)
    }

    private static func start(
        policy: ClusterNodeListenerPolicy,
        adapter: ClusterNodeAgentTransportSecurityAdapter,
        bindPort: NWEndpoint.Port
    ) async throws -> (listener: ClusterQUICListener, port: UInt16) {
        guard adapter.side == .server else { throw ClusterQUICLinkError.invalidRole }
        let (listener, port) = try await QUICListener.start(
            policy: policy, bindPort: bindPort, tls: enrolledTLS(adapter)
        ) { connection, peer in
            ClusterQUICLink(connection: connection, authenticatedPeer: peer)
        }
        return (ClusterQUICListener(listener: listener), port)
    }

    public func cancel() { listener.cancel() }

    package func shutdown() async { try? await listener.shutdown() }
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
    private let connection: QUICGroup
    private let exchangedStream = Mutex(false)

    fileprivate init(connection: QUICGroup, invitation: ClusterEnrollmentInvitation, observation: EnrollmentTLSObservation) {
        self.connection = connection
        self.invitation = invitation
        peer = observation.peer
        channelBinding = observation.channelBinding
    }

    static func connect(
        invitation: ClusterEnrollmentInvitation, controlIdentity: ClusterCertificateIdentityHandle,
        handshakeTimeout: Duration
    ) async throws -> ClusterEnrollmentQUICLink {
        let endpoint = try ClusterEnrollmentAddress(invitation.nodeAddress)
        let profile = try QUICEnrollmentTLS(invitation: invitation, identity: .control(controlIdentity)).profile()
        let (connection, observation) = try await connectQUIC(
            host: NWEndpoint.Host(endpoint.host), port: endpoint.port, tls: profile, handshakeTimeout: handshakeTimeout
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
        policy: ClusterNodeListenerPolicy, invitation: ClusterEnrollmentInvitation
    ) async throws -> ClusterEnrollmentQUICListener {
        let endpoint = try ClusterEnrollmentAddress(invitation.nodeAddress)
        guard endpoint.port == policy.port, let port = NWEndpoint.Port(rawValue: policy.port) else {
            throw ClusterQUICLinkError.invalidEndpoint
        }
        let identity = try ClusterEnrollmentTLSIdentity.prepare(for: invitation)
        let profile = try QUICEnrollmentTLS(invitation: invitation, identity: .worker(identity)).profile()
        let (listener, _) = try await QUICListener.start(policy: policy, bindPort: port, tls: profile) { connection, observation in
            ClusterEnrollmentQUICLink(connection: connection, invitation: invitation, observation: observation)
        }
        return ClusterEnrollmentQUICListener(listener: listener)
    }

    func shutdown() async throws { try await listener.shutdown() }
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
            async let drained: Void? = try? acceptedGroups.drain()
            await nativeClosure.wait()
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

    func shutdown() async throws {
        cancel()
        await admission.shutdown()
        defer { listener.withLock { $0 = nil } }
        async let drained: Void = acceptedGroups.drain()
        try await nativeClosure.waitForTerminal()
        try await drained
    }

    deinit { cancel() }
}

private final class QUICAcceptedGroups: Sendable {
    private struct State {
        var accepting = true
        var groups: [UUID: QUICGroup] = [:]
    }

    private let limit: Int
    private let state = Mutex(State())

    init(limit: Int) { self.limit = limit }

    func start(_ group: QUICGroup, id: UUID) throws -> QUICReadiness {
        try state.withLock { state in
            guard state.accepting else { throw ClusterQUICLinkError.closed }
            guard state.groups.count < limit else { throw ClusterQUICLinkError.streamLimit }
            state.groups[id] = group
            return group.start()
        }
    }

    func remove(_ id: UUID) {
        _ = state.withLock { $0.groups.removeValue(forKey: id) }
    }

    func cancel() {
        let groups = state.withLock { state in
            state.accepting = false
            return Array(state.groups.values)
        }
        for group in groups { group.cancel() }
    }

    func drain() async throws {
        let groups = state.withLock { Array($0.groups.values) }
        try await withThrowingTaskGroup(of: Void.self) { tasks in
            for group in groups { tasks.addTask { try await group.waitForTerminal() } }
            try await tasks.waitForAll()
        }
    }
}

public actor ClusterQUICStream {
    public static let maximumChunkBytes = 16 * 1_024

    private static let cancellationCode: UInt64 = 0x17

    private struct NativeStream {
        let connection: NWConnection
        var gracefullyFinished = false
    }

    private let native: Mutex<NativeStream?>
    private let slot: QUICSlot
    private let peerCredit: QUICPeerStreamCredit?
    private let activity: @Sendable () async throws -> Void
    private let onRetire: @Sendable () -> Void
    private let pendingWrite = QUICPendingOperation<Void>()
    private let pendingRead = QUICPendingOperation<(Data?, Bool)>()
    private var sending = false
    private var receiving = false
    private var sendFinished = false
    private var readFinished = false

    fileprivate init(
        connection: NWConnection,
        slot: QUICSlot,
        activity: @escaping @Sendable () async throws -> Void,
        peerCredit: QUICPeerStreamCredit?, onRetire: @escaping @Sendable () -> Void
    ) {
        self.native = Mutex(NativeStream(connection: connection))
        self.slot = slot
        self.activity = activity
        self.peerCredit = peerCredit
        self.onRetire = onRetire
    }

    /// One reader and one writer may operate concurrently. Each write is bounded.
    public func send(_ bytes: Data, priority: ClusterLinkStreamPriority = .control) async throws {
        guard (1...Self.maximumChunkBytes).contains(bytes.count) else { throw ClusterQUICLinkError.invalidChunkSize }
        try await send(bytes, context: contentContext(priority: priority))
    }

    public func sendFrame(
        _ payload: Data, maximumPayloadBytes: Int = ClusterQUICStream.maximumChunkBytes,
        priority: ClusterLinkStreamPriority = .control
    ) async throws {
        let header = try ClusterLinkFrame.header(for: payload.count, limit: maximumPayloadBytes)
        guard !sending else { throw ClusterQUICLinkError.streamBusy }
        sending = true
        defer { sending = false }
        let context = contentContext(priority: priority)
        do {
            try await writeChunk(header, context: context)
            for start in stride(from: payload.startIndex, to: payload.endIndex, by: Self.maximumChunkBytes) {
                let end = min(start + Self.maximumChunkBytes, payload.endIndex)
                try await writeChunk(payload[start..<end], context: context)
            }
        } catch {
            cancel()
            throw error
        }
    }

    public func finishSending() async throws {
        try await send(nil, context: .finalMessage)
    }

    private func send(_ bytes: Data?, context: NWConnection.ContentContext) async throws {
        guard !sending else { throw ClusterQUICLinkError.streamBusy }
        sending = true
        defer { sending = false }
        try await writeChunk(bytes, context: context)
    }

    private func contentContext(priority: ClusterLinkStreamPriority) -> NWConnection.ContentContext {
        NWConnection.ContentContext(identifier: "hostwright-cluster", priority: priority == .control ? 1 : 0)
    }

    private func writeChunk(_ bytes: Data?, context: NWConnection.ContentContext) async throws {
        guard !sendFinished, let connection = native.withLock({ $0?.connection }) else { throw ClusterQUICLinkError.closed }
        try await activity()
        try await withTaskCancellationHandler {
            try await pendingWrite.perform { complete in
                connection.send(content: bytes, contentContext: context, isComplete: true, completion: .contentProcessed { error in
                    if let error { complete(.failure(error)) } else { complete(.success(())) }
                })
            }
        } onCancel: {
            cancel()
        }
        if bytes == nil {
            sendFinished = true
            retireIfFinished()
        }
    }

    /// Returns up to the requested number of bytes, or nil after the peer's FIN.
    public func receive(minimumBytes: Int = 1, maximumBytes: Int = maximumChunkBytes) async throws -> Data? {
        try await read(minimumBytes: minimumBytes, maximumBytes: maximumBytes, reportActivity: true)
    }

    public func receiveFrame(maximumPayloadBytes: Int = ClusterQUICStream.maximumChunkBytes) async throws -> Data? {
        try ClusterLinkFrame.validate(limit: maximumPayloadBytes)
        guard !receiving else { throw ClusterQUICLinkError.streamBusy }
        receiving = true
        defer { receiving = false }
        do {
            let headerBytes = ClusterLinkFrame.headerBytes
            guard let header = try await readChunk(minimumBytes: headerBytes, maximumBytes: headerBytes, reportActivity: true) else {
                return nil
            }
            let length = try ClusterLinkFrame.payloadLength(header: header, limit: maximumPayloadBytes)
            var payload = Data()
            while payload.count < length {
                let chunk = min(length - payload.count, Self.maximumChunkBytes)
                guard let bytes = try await readChunk(minimumBytes: chunk, maximumBytes: chunk, reportActivity: true),
                      bytes.count == chunk else { throw ClusterLinkFrameError.truncated }
                payload.append(bytes)
            }
            return payload
        } catch {
            cancel()
            throw error
        }
    }

    fileprivate func receiveOpenMarker() async throws -> ClusterLinkStreamPriority {
        guard let marker = try await read(minimumBytes: 1, maximumBytes: 1, reportActivity: false)?.first,
              let priority = ClusterLinkStreamPriority(rawValue: marker) else {
            throw ClusterQUICLinkError.invalidNegotiation
        }
        return priority
    }

    private func read(minimumBytes: Int, maximumBytes: Int, reportActivity: Bool) async throws -> Data? {
        guard (1...Self.maximumChunkBytes).contains(maximumBytes), (1...maximumBytes).contains(minimumBytes) else {
            throw ClusterQUICLinkError.invalidChunkSize
        }
        guard !receiving else { throw ClusterQUICLinkError.streamBusy }
        receiving = true
        defer { receiving = false }
        return try await readChunk(minimumBytes: minimumBytes, maximumBytes: maximumBytes, reportActivity: reportActivity)
    }

    private func readChunk(minimumBytes: Int, maximumBytes: Int, reportActivity: Bool) async throws -> Data? {
        if readFinished { return nil }
        guard let connection = native.withLock({ $0?.connection }) else { throw ClusterQUICLinkError.closed }
        let (data, finished) = try await withTaskCancellationHandler {
            try await pendingRead.perform { result in
                connection.receive(minimumIncompleteLength: minimumBytes, maximumLength: maximumBytes) { bytes, context, complete, error in
                    if let error {
                        result(.failure(error))
                    } else if let bytes, !bytes.isEmpty {
                        result(.success((bytes, complete && context?.isFinal == true)))
                    } else if complete {
                        result(.success((nil, true)))
                    } else {
                        result(.failure(ClusterQUICLinkError.unexpectedRead))
                    }
                }
            }
        } onCancel: {
            cancel()
        }
        if reportActivity { try await activity() }
        readFinished = finished
        if finished { retireIfFinished() }
        return data
    }

    private func retireIfFinished() {
        guard sendFinished && readFinished else { return }
        native.withLock { $0?.gracefullyFinished = true }
        onRetire()
        slot.release()
        peerCredit?.retire()
    }

    public nonisolated func cancel() {
        let retired = native.withLock { current in
            let retired = current
            current = nil
            return retired
        }
        guard let retired else { return }
        pendingRead.close()
        pendingWrite.close()
        onRetire()
        let connection = retired.connection
        if !retired.gracefullyFinished, connection.state == .ready,
           let metadata = connection.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata {
            // A bare Network.framework cancellation may leave the peer waiting for stream data.
            metadata.streamApplicationErrorCode = Self.cancellationCode
        }
        connection.cancel()
        slot.release()
    }

    deinit {
        switch (sendFinished, readFinished) {
        case (true, true): break
        default: cancel()
        }
        slot.release()
    }
}

private final class QUICGroup: Sendable {
    let streams: AsyncStream<ClusterQUICStream>

    private let incoming: AsyncStream<ClusterQUICStream>.Continuation
    private let native: Mutex<NWConnectionGroup?>
    private let queue: DispatchQueue
    private let outbound = QUICSlots(limit: ClusterQUICLink.maximumStreamsPerPeer)
    private let nativeClosure = QUICClosure()
    private let activeStreams = QUICActiveStreams()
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
                // Network.framework can deliver implicit streams. Publish only explicit peer opens.
                let priority = try? await withQUICTimeout(.seconds(10)) {
                    try await ready.wait()
                    guard let quic = connection.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata,
                          quic.streamIdentifier & 3 == incomingStreamBits else {
                        throw ClusterQUICLinkError.invalidNegotiation
                    }
                    return try await stream.receiveOpenMarker()
                }
                guard let priority, let admitted = inbound.acquire(priority: priority), slot.transfer(to: admitted) else {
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
                  let protocolName = metadata.negotiatedALPN, tls.applicationProtocol == protocolName,
                  metadata.remoteMaxStreamsUnidirectional == 0,
                  metadata.remoteMaxStreamsBidirectional > 0 else {
                throw ClusterQUICLinkError.invalidNegotiation
            }
            let peer = try tls.authenticate(metadata.securityProtocolMetadata)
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
                try await stream.send(Data([priority.rawValue]))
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

    func waitForShutdown() async { await nativeClosure.wait() }

    func waitForTerminal() async throws { try await nativeClosure.waitForTerminal() }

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
            onRetire: { activeStreams.remove(id) }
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
                stream?.cancel()
                peerCredit?.retire()
            case .cancelled:
                ready?.fail(ClusterQUICLinkError.closed)
                stream?.cancel()
                peerCredit?.retire()
            default: break
            }
        }
        guard activeStreams.insert(id, cancel: { [weak stream] in stream?.cancel() }) else {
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

private func quicParameters<Peer: Sendable>(
    tls: QUICTLSProfile<Peer>, queue: DispatchQueue, idleSeconds: Int
) throws -> NWParameters {
    let options = NWProtocolQUIC.Options(alpn: [tls.applicationProtocol])
    options.direction = .bidirectional
    options.idleTimeout = idleSeconds * 1_000
    options.initialMaxData = 1_048_576
    options.initialMaxStreamDataBidirectionalLocal = 262_144
    options.initialMaxStreamDataBidirectionalRemote = 262_144
    // Network.framework can allocate an implicit stream alongside application streams.
    options.initialMaxStreamsBidirectional = ClusterQUICLink.maximumNativeStreamsPerPeer
    options.initialMaxStreamsUnidirectional = 0
    try tls.configure(options.securityProtocolOptions, queue)
    return NWParameters(quic: options)
}

private func quicPeerAddress(_ group: NWConnectionGroup) -> String? {
    guard let members = (group.descriptor as? NWMultiplexGroup)?.members, members.count == 1,
          case .hostPort(let host, _) = members[0] else { return nil }
    switch host {
    case .ipv4:
        return host.debugDescription
    case .ipv6:
        return host.debugDescription.split(separator: "%", maxSplits: 1).first.map(String.init)
    case .name:
        return nil
    @unknown default:
        return nil
    }
}
