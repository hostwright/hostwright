import Darwin
import Foundation
import HostwrightNetworking
import HostwrightRuntime
import XCTest
@testable import HostwrightNetworkHelperCore

@MainActor
final class NetworkHelperSocketHandoffTests: XCTestCase {
    func testConnectedTCPIsTransferredAcrossPrivateUnixSocketWithIndependentOwnership() async throws {
        let fixture = try RuntimeSocketFixture()
        defer { fixture.remove() }
        let data = try connectedTCPPair()
        defer { Darwin.close(data.peer) }
        let queue = NetworkHelperSocketHandoffQueue()
        let target = try makeTarget()
        let pid = getpid()
        let listener = fixture.listener.descriptor
        let receiver = Task.detached {
            let channel = try acceptChannel(listener)
            defer { Darwin.close(channel) }
            try NetworkHelperSocketHandoff.receive(fromHelper: channel, helperPID: pid, into: queue, authenticator: localAuthenticator) {
                guard $0 == target else { throw NetworkHelperSocketHandoffError.invalidTarget }
            }
        }

        let sent = Result {
            defer { Darwin.close(data.transfer) }
            try fixture.directory.withConnectedSocket(timeoutMilliseconds: 1_000) { channel in
                try sendLocal(target, dataDescriptor: data.transfer, to: channel)
                XCTAssertGreaterThanOrEqual(fcntl(data.transfer, F_GETFD), 0)
            }
        }
        try await receiver.value
        try sent.get()

        var received = queue.pop()
        XCTAssertEqual(received?.target, target)
        XCTAssertNil(queue.pop())
        try sendByte(0x41, to: data.peer)
        try await XCTUnwrap(received).withDescriptor { @Sendable descriptor in
            XCTAssertEqual(fcntl(descriptor, F_GETFD) & FD_CLOEXEC, FD_CLOEXEC)
            XCTAssertEqual(try receiveByte(from: descriptor), 0x41)
            try sendByte(0x42, to: descriptor)
        }
        XCTAssertEqual(try receiveByte(from: data.peer), 0x42)
        received = nil
        XCTAssertNil(try receiveByte(from: data.peer))
    }

    func testScopedGatewayTransferChecksTheActualListeningAddressAndPort() async throws {
        guard let address = firstActiveNonLoopbackIPv4() else { throw XCTSkip("No active non-loopback IPv4 interface is available.") }
        let queue = NetworkHelperSocketHandoffQueue()
        let data = try connectedTCPPair(address: address)
        defer { Darwin.close(data.peer) }
        let gateway = try NetworkHelperSocketHandoffTarget.GatewayScope(
            dnsUUID: UUID(), generation: 2, fencingToken: UUID(), listenAddress: address
        )
        let target = try NetworkHelperSocketHandoffTarget(
            projectUUID: UUID(), assignmentUUID: UUID(), nodeUUID: UUID(), serviceName: "api", port: data.port, gateway: gateway
        )
        let differentPort: UInt16 = data.port == 65_535 ? data.port - 1 : data.port + 1
        let mismatched = try NetworkHelperSocketHandoffTarget(
            projectUUID: target.projectUUID, assignmentUUID: target.assignmentUUID, nodeUUID: target.nodeUUID,
            serviceName: target.serviceName, port: differentPort, gateway: gateway
        )
        let channel = try socketPair()
        defer { Darwin.close(channel.peer); Darwin.close(channel.transfer) }
        XCTAssertThrowsError(try sendLocal(mismatched, dataDescriptor: data.transfer, to: channel.peer)) {
            XCTAssertEqual($0 as? NetworkHelperSocketHandoffError, .invalidSocket)
        }
        XCTAssertThrowsError(try NetworkHelperSocketHandoffTarget(
            projectUUID: UUID(), assignmentUUID: UUID(), nodeUUID: UUID(), serviceName: "api", port: data.port,
            socketKind: .ingressUpstream, gateway: gateway
        ))
        let passed = try await exchange(target, dataDescriptor: data.transfer, queue: queue) {
            guard $0 == target else { throw NetworkHelperSocketHandoffError.invalidTarget }
        }
        try passed.sent.get()
        try passed.received.get()
        let received = try XCTUnwrap(queue.pop())
        XCTAssertEqual(received.target.gateway, gateway)
        try sendByte(0x43, to: data.peer)
        try await received.withDescriptor { @Sendable descriptor in
            XCTAssertEqual(try receiveByte(from: descriptor), 0x43)
        }
    }

    func testHostAccessSamePortOnTwoProjectGatewaysTransfersBothAcceptedSockets() async throws {
        let addresses = Array(activeNonLoopbackIPv4Addresses().prefix(2))
        guard addresses.count == 2 else { throw XCTSkip("Two active non-loopback IPv4 addresses are required.") }
        let fixture = try RuntimeSocketFixture()
        defer { fixture.remove() }
        let loopback = try makeLoopbackTCPServer()
        defer { Darwin.close(loopback.descriptor) }
        let directory = fixture.directory
        let broker = NetworkHelperHostAccessBroker(runtimeDirectoryURL: directory.directoryURL) { target, descriptor, _ in
            try directory.withConnectedSocket(timeoutMilliseconds: 1_000) { channel in
                try sendLocal(target, dataDescriptor: descriptor, to: channel)
            }
        }
        let node = UUID()
        let gateways = addresses.map { address in
            let project = UUID(), assignment = UUID()
            let identity = NetworkHelperDNSIdentity(projectUUID: project.uuidString.lowercased(), dnsUUID: UUID().uuidString.lowercased(),
                                                    generation: 1, fencingToken: UUID().uuidString.lowercased())
            let cluster = ProjectClusterServiceTarget(projectUUID: project, assignmentUUID: assignment, serviceName: "api", nodeUUIDs: [node])
            let binding = ProjectDNSHostAccessBinding(clusterTarget: cluster, listenAddress: address, clientCIDR: "\(address)/32", port: loopback.port)
            return (identity: identity, binding: binding, assignment: assignment)
        }
        defer { gateways.forEach { broker.remove(identity: $0.identity) } }
        for route in gateways { XCTAssertNotNil(try broker.apply(identity: route.identity, bindings: [route.binding])) }
        let queue = NetworkHelperSocketHandoffQueue()
        let listener = fixture.listener.descriptor
        let pid = getpid()
        @Sendable func receiveOne() throws {
            let channel = try acceptChannel(listener)
            defer { Darwin.close(channel) }
            try NetworkHelperSocketHandoff.receive(fromHelper: channel, helperPID: pid, into: queue, authenticator: localAuthenticator) { target in
                guard let route = gateways.first(where: { $0.identity.projectUUID == target.projectUUID.uuidString.lowercased() }),
                      target.gateway?.dnsUUID == UUID(uuidString: route.identity.dnsUUID),
                      target.gateway?.listenAddress == route.binding.listenAddress, target.nodeUUID == node,
                      target.assignmentUUID == route.assignment, target.serviceName == "api",
                      target.gateway?.generation == route.identity.generation,
                      target.gateway?.fencingToken == UUID(uuidString: route.identity.fencingToken),
                      target.port == UInt16(loopback.port) else { throw NetworkHelperSocketHandoffError.invalidTarget }
            }
        }
        let receiver = Task.detached {
            for _ in gateways { try receiveOne() }
        }
        var clients: [Int32] = []
        defer { clients.forEach { Darwin.close($0) } }
        for address in addresses { clients.append(try connectTCP(address: address, port: loopback.port)) }
        try await receiver.value

        for (index, client) in clients.enumerated() { try sendByte(UInt8(index + 1), to: client) }
        for _ in gateways {
            let socket = try XCTUnwrap(queue.pop())
            let index = try XCTUnwrap(addresses.firstIndex { $0 == socket.target.gateway?.listenAddress })
            try await socket.withDescriptor { @Sendable descriptor in
                XCTAssertEqual(try receiveByte(from: descriptor), UInt8(index + 1))
                try sendByte(UInt8(index + 10), to: descriptor)
            }
        }
        for (index, client) in clients.enumerated() { XCTAssertEqual(try receiveByte(from: client), UInt8(index + 10)) }
        XCTAssertNil(queue.pop())

        // Withdrawing one project must leave the other listener usable on the same node and port.
        broker.remove(identity: gateways[0].identity)
        XCTAssertNil(broker.sha256(identity: gateways[0].identity))
        XCTAssertNotNil(broker.sha256(identity: gateways[1].identity))
        let survivor = try connectTCP(address: addresses[1], port: loopback.port)
        defer { Darwin.close(survivor) }
        try await Task.detached { try receiveOne() }.value
        let socket = try XCTUnwrap(queue.pop())
        XCTAssertEqual(socket.target.assignmentUUID, gateways[1].assignment)
        try sendByte(42, to: survivor)
        try await socket.withDescriptor { @Sendable descriptor in
            XCTAssertEqual(try receiveByte(from: descriptor), 42)
        }
        XCTAssertNil(queue.pop())
    }

    func testGatewayBindFailureReleasesListenersOpenedEarlierInTheBatch() throws {
        guard let address = firstActiveNonLoopbackIPv4() else { throw XCTSkip("No active non-loopback IPv4 interface is available.") }
        let fixture = try RuntimeSocketFixture()
        defer { fixture.remove() }
        let firstPort = try makeLoopbackTCPServer()
        defer { Darwin.close(firstPort.descriptor) }
        let secondPort = try makeLoopbackTCPServer()
        defer { Darwin.close(secondPort.descriptor) }

        func identity(_ project: UUID) -> NetworkHelperDNSIdentity {
            .init(projectUUID: project.uuidString.lowercased(), dnsUUID: UUID().uuidString.lowercased(),
                  generation: 1, fencingToken: UUID().uuidString.lowercased())
        }
        func binding(_ project: UUID, service: String, port: Int) -> ProjectDNSHostAccessBinding {
            let target = ProjectClusterServiceTarget(projectUUID: project, assignmentUUID: UUID(),
                                                     serviceName: service, nodeUUIDs: [UUID()])
            return .init(clusterTarget: target, listenAddress: address, clientCIDR: "\(address)/32", port: port)
        }

        let directory = fixture.directory.directoryURL
        let occupied = NetworkHelperHostAccessBroker(runtimeDirectoryURL: directory)
        let candidate = NetworkHelperHostAccessBroker(runtimeDirectoryURL: directory)
        let occupiedProject = UUID()
        let candidateProject = UUID()
        let occupiedIdentity = identity(occupiedProject)
        let candidateIdentity = identity(candidateProject)
        defer {
            occupied.remove(identity: occupiedIdentity)
            candidate.remove(identity: candidateIdentity)
        }
        XCTAssertNotNil(try occupied.apply(identity: occupiedIdentity,
            bindings: [binding(occupiedProject, service: "occupied", port: secondPort.port)]))
        let first = binding(candidateProject, service: "a-first", port: firstPort.port)
        let collision = binding(candidateProject, service: "z-collision", port: secondPort.port)
        XCTAssertThrowsError(try candidate.apply(identity: candidateIdentity, bindings: [first, collision])) {
            XCTAssertEqual($0 as? NetworkHelperError, .bindingUnavailable)
        }
        XCTAssertFalse(candidate.hasActiveBindings)
        XCTAssertTrue(occupied.hasActiveBindings)
        XCTAssertNotNil(try candidate.apply(identity: candidateIdentity, bindings: [first]))
    }

    func testIngressSocketPairUsesTheSameHandoffAndRejectsUnknownTarget() async throws {
        let queue = NetworkHelperSocketHandoffQueue()
        let allowed = try makeTarget(kind: .ingressUpstream)
        let unknown = try makeTarget(kind: .ingressUpstream)
        let refused = try socketPair()
        defer { Darwin.close(refused.peer) }
        let outcome = try await exchange(unknown, dataDescriptor: refused.transfer, queue: queue) {
            guard $0 == allowed else { throw NetworkHelperSocketHandoffError.invalidTarget }
        }
        expect(outcome.sent, .refused)
        expect(outcome.received, .invalidTarget)
        XCTAssertNil(queue.pop())
        XCTAssertNil(try receiveByte(from: refused.peer))

        let ingress = try socketPair()
        defer { Darwin.close(ingress.peer) }
        let accepted = try await exchange(allowed, dataDescriptor: ingress.transfer, queue: queue) {
            guard $0 == allowed else { throw NetworkHelperSocketHandoffError.invalidTarget }
        }
        try accepted.sent.get()
        try accepted.received.get()
        try sendByte(0x49, to: ingress.peer)
        try await XCTUnwrap(queue.pop()).withDescriptor { @Sendable descriptor in
            XCTAssertEqual(try receiveByte(from: descriptor), 0x49)
        }
        XCTAssertNil(try receiveByte(from: ingress.peer))
    }

    func testQueueClosesOverflowAndRejectsReplayAfterDequeue() async throws {
        let queue = NetworkHelperSocketHandoffQueue()
        let firstTarget = try makeTarget(kind: .ingressUpstream)
        for index in 0..<NetworkHelperSocketHandoffQueue.capacity {
            let data = try socketPair()
            defer { Darwin.close(data.peer) }
            let target = index == 0 ? firstTarget : try makeTarget(kind: .ingressUpstream)
            let outcome = try await exchange(target, dataDescriptor: data.transfer, queue: queue) {
                guard $0 == target else { throw NetworkHelperSocketHandoffError.invalidTarget }
            }
            try outcome.sent.get()
            try outcome.received.get()
        }
        let overflow = try socketPair()
        defer { Darwin.close(overflow.peer) }
        let overflowTarget = try makeTarget(kind: .ingressUpstream)
        let rejected = try await exchange(overflowTarget, dataDescriptor: overflow.transfer, queue: queue) {
            guard $0 == overflowTarget else { throw NetworkHelperSocketHandoffError.invalidTarget }
        }
        expect(rejected.sent, .refused)
        expect(rejected.received, .queueFull)
        XCTAssertNil(try receiveByte(from: overflow.peer))
        XCTAssertEqual(queue.pop()?.target, firstTarget)

        let replay = try socketPair()
        defer { Darwin.close(replay.peer) }
        let duplicate = try await exchange(firstTarget, dataDescriptor: replay.transfer, queue: queue) {
            guard $0 == firstTarget else { throw NetworkHelperSocketHandoffError.invalidTarget }
        }
        expect(duplicate.sent, .refused)
        expect(duplicate.received, .queueFull)
        XCTAssertNil(try receiveByte(from: replay.peer))

        var queued = 0
        while queue.pop() != nil { queued += 1 }
        XCTAssertEqual(queued, NetworkHelperSocketHandoffQueue.capacity - 1)
    }

    func testPendingAcknowledgementReservesCapacityWithoutBlockingDequeue() async throws {
        let queue = NetworkHelperSocketHandoffQueue()
        let sockets = try (0..<NetworkHelperSocketHandoffQueue.capacity + 1).map { _ in
            let target = try makeTarget(kind: .ingressUpstream)
            let data = try socketPair()
            Darwin.close(data.peer)
            return NetworkHelperReceivedSocket(target: target, descriptor: data.transfer)
        }
        let staged = sockets[NetworkHelperSocketHandoffQueue.capacity - 1]
        let surplus = try XCTUnwrap(sockets.last)
        let first = try XCTUnwrap(sockets.first)
        for socket in sockets.prefix(NetworkHelperSocketHandoffQueue.capacity - 1) {
            try queue.insert(socket) {}
        }

        let acknowledging = expectation(description: "One handoff is waiting for its receipt")
        let drained = expectation(description: "The queue drains while that receipt is pending")
        let release = DispatchSemaphore(value: 0)
        let insertion = Task.detached {
            try queue.insert(staged) {
                acknowledging.fulfill()
                guard release.wait(timeout: .now() + 8) == .success else {
                    throw NetworkHelperSocketHandoffError.timedOut
                }
            }
        }
        await fulfillment(of: [acknowledging], timeout: 3)
        let dispatcher = Task.detached {
            XCTAssertThrowsError(try queue.insert(surplus) { XCTFail("No queue slot is available.") }) {
                XCTAssertEqual($0 as? NetworkHelperSocketHandoffError, .queueFull)
            }
            XCTAssertEqual(queue.pop()?.target, first.target)
            XCTAssertThrowsError(try queue.insert(staged) { XCTFail("The handoff is already reserved.") }) {
                XCTAssertEqual($0 as? NetworkHelperSocketHandoffError, .queueFull)
            }
            var removed = 1
            while let socket = queue.pop() {
                XCTAssertNotEqual(socket.target, staged.target)
                removed += 1
            }
            XCTAssertEqual(removed, NetworkHelperSocketHandoffQueue.capacity - 1)
            drained.fulfill()
        }
        await fulfillment(of: [drained], timeout: 3)
        release.signal()
        try await dispatcher.value
        try await insertion.value
        XCTAssertEqual(queue.pop()?.target, staged.target)
        XCTAssertNil(queue.pop())
    }

    func testFailedHandoffAcknowledgementReleasesItsReservation() throws {
        let queue = NetworkHelperSocketHandoffQueue()
        let target = try makeTarget(kind: .ingressUpstream)
        let pair = try socketPair()
        defer { Darwin.close(pair.peer) }
        let socket = NetworkHelperReceivedSocket(target: target, descriptor: pair.transfer)
        XCTAssertThrowsError(try queue.insert(socket) { throw NetworkHelperSocketHandoffError.timedOut }) {
            XCTAssertEqual($0 as? NetworkHelperSocketHandoffError, .timedOut)
        }
        XCTAssertNil(queue.pop())
        try queue.insert(socket) {}
        XCTAssertEqual(queue.pop()?.target, target)
    }

    func testQueueResetPreventsAcknowledgingSocketFromReappearing() throws {
        let queue = NetworkHelperSocketHandoffQueue()
        let target = try makeTarget(kind: .ingressUpstream)
        let original = try socketPair()
        defer { Darwin.close(original.peer) }
        let replacement = try socketPair()
        defer { Darwin.close(replacement.peer) }
        let pending = NetworkHelperReceivedSocket(target: target, descriptor: original.transfer)
        let current = NetworkHelperReceivedSocket(target: target, descriptor: replacement.transfer)

        XCTAssertThrowsError(try queue.insert(pending) {
            queue.removeAll()
            try queue.insert(current) {}
        }) {
            XCTAssertEqual($0 as? NetworkHelperSocketHandoffError, .refused)
        }

        XCTAssertTrue(queue.pop() === current)
        XCTAssertNil(queue.pop())
        XCTAssertThrowsError(try queue.insert(pending) {}) {
            XCTAssertEqual($0 as? NetworkHelperSocketHandoffError, .queueFull)
        }
    }

    func testIngressRefusesNamedAndUnconnectedSocketsBeforeSendingMetadata() throws {
        let fixture = try RuntimeSocketFixture()
        defer { fixture.remove() }
        let control = try socketPair()
        defer {
            Darwin.close(control.peer)
            Darwin.close(control.transfer)
        }
        let target = try makeTarget(kind: .ingressUpstream)
        let disconnected = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard disconnected >= 0 else { throw NetworkHelperSocketHandoffError.invalidSocket }
        defer { Darwin.close(disconnected) }
        XCTAssertThrowsError(try sendLocal(target, dataDescriptor: disconnected, to: control.peer)) {
            XCTAssertEqual($0 as? NetworkHelperSocketHandoffError, .invalidSocket)
        }
        try fixture.directory.withConnectedSocket(timeoutMilliseconds: 1_000) { namedClient in
            let namedServer = try acceptChannel(fixture.listener.descriptor)
            defer { Darwin.close(namedServer) }
            for descriptor in [namedClient, namedServer] {
                XCTAssertThrowsError(try sendLocal(target, dataDescriptor: descriptor, to: control.peer)) {
                    XCTAssertEqual($0 as? NetworkHelperSocketHandoffError, .invalidSocket)
                }
            }
        }
        var event = pollfd(fd: control.transfer, events: Int16(POLLIN), revents: 0)
        XCTAssertEqual(Darwin.poll(&event, 1, 0), 0)
    }

    func testProductionRefusesWrongHelperPIDAndUnsignedDaemonBeforeHandoff() async throws {
        let channel = try socketPair()
        defer {
            Darwin.close(channel.peer)
            Darwin.close(channel.transfer)
        }
        let fixture = try RuntimeSocketFixture()
        defer { fixture.remove() }
        let data = try socketPair()
        defer {
            Darwin.close(data.peer)
            Darwin.close(data.transfer)
        }
        let queue = NetworkHelperSocketHandoffQueue()
        XCTAssertThrowsError(try NetworkHelperSocketHandoff.receive(
            fromHelper: channel.peer, helperPID: getpid() + 1, into: queue
        ) { _ in XCTFail("Authorization ran before process authentication.") }) {
            XCTAssertEqual($0 as? NetworkHelperCodeIdentityError, .processMismatch)
        }
        XCTAssertNil(queue.pop())

        let listener = fixture.listener.descriptor
        let peer = Task.detached {
            let channel = try acceptChannel(listener)
            defer { Darwin.close(channel) }
            return try receiveByte(from: channel)
        }
        XCTAssertThrowsError(try NetworkHelperSocketHandoff.send(
            target: makeTarget(kind: .ingressUpstream), dataDescriptor: data.transfer, daemonRuntimeDirectory: fixture.directory.directoryURL
        )) {
            XCTAssertTrue($0 is NetworkHelperCodeIdentityError, "Unexpected authentication result: \($0)")
        }
        let unauthenticatedData = try await peer.value
        XCTAssertNil(unauthenticatedData)
        XCTAssertGreaterThanOrEqual(fcntl(data.transfer, F_GETFD), 0)
    }

    func testIngressHandoffRequiresExactlyOneMatchingRouteScope() throws {
        XCTAssertThrowsError(try NetworkHelperSocketHandoffTarget(
            projectUUID: UUID(), assignmentUUID: UUID(), nodeUUID: UUID(), serviceName: "api", port: 8080,
            socketKind: .ingressUpstream
        )) {
            XCTAssertEqual($0 as? NetworkHelperSocketHandoffError, .invalidTarget)
        }
        let ingress = try XCTUnwrap(makeTarget(kind: .ingressUpstream).ingress)
        XCTAssertThrowsError(try NetworkHelperSocketHandoffTarget(
            projectUUID: UUID(), assignmentUUID: UUID(), nodeUUID: UUID(), serviceName: "api", port: 8080,
            socketKind: .gatewayTCP, ingress: ingress
        )) {
            XCTAssertEqual($0 as? NetworkHelperSocketHandoffError, .invalidTarget)
        }
    }

    func testExpiredIngressDeadlineWithholdsConnectionConfirmation() throws {
        let pair = try socketPair()
        defer { Darwin.close(pair.peer) }
        let deadline = NetworkHelperConnectionHandler.monotonicMilliseconds() - 1
        let target = try makeTarget(kind: .ingressUpstream, deadline: deadline)
        let socket = NetworkHelperReceivedSocket(target: target, descriptor: pair.transfer)
        XCTAssertThrowsError(try NetworkHelperSocketHandoff.connectionBudget(for: target)) {
            XCTAssertEqual($0 as? NetworkHelperSocketHandoffError, .timedOut)
        }
        XCTAssertThrowsError(try socket.confirmIngressConnection()) {
            XCTAssertEqual($0 as? NetworkHelperSocketHandoffError, .timedOut)
        }
        withExtendedLifetime(socket) {
            var event = pollfd(fd: pair.peer, events: Int16(POLLIN), revents: 0)
            XCTAssertEqual(Darwin.poll(&event, 1, 0), 0)
        }
    }

    private func makeTarget(
        kind: NetworkHelperSocketHandoffTarget.SocketKind = .gatewayTCP, deadline: Int64? = nil
    ) throws -> NetworkHelperSocketHandoffTarget {
        let ingress = kind == .ingressUpstream ? try NetworkHelperSocketHandoffTarget.IngressScope(
            dnsUUID: UUID(), generation: 1, fencingToken: UUID(), listenerName: "api", hostname: "api.internal",
            pathPrefix: "/v1", protocolName: .http, method: "GET",
            waitsForConnection: deadline == nil ? nil : true, connectionDeadlineMilliseconds: deadline
        ) : nil
        return try NetworkHelperSocketHandoffTarget(
            projectUUID: UUID(), assignmentUUID: UUID(), nodeUUID: UUID(), serviceName: "api", port: 8080,
            socketKind: kind, ingress: ingress
        )
    }

    private func expect(_ result: Result<Void, any Error>, _ expected: NetworkHelperSocketHandoffError) {
        XCTAssertThrowsError(try result.get()) {
            XCTAssertEqual($0 as? NetworkHelperSocketHandoffError, expected, "Unexpected transfer error: \($0)")
        }
    }
}

struct RuntimeSocketFixture {
    private let parent: URL
    let directory: ContainerizationHelperRuntimeDirectory
    let listener: ContainerizationHelperSocketLease

    init() throws {
        parent = URL(fileURLWithPath: "/tmp/hwfd-\(UUID().uuidString.prefix(12))", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            directory = try ContainerizationHelperRuntimeDirectory.prepare(
                at: parent.appendingPathComponent("run", isDirectory: true), socketName: NetworkHelperSocketHandoff.socketName
            )
            listener = try directory.makeListeningSocket()
        } catch {
            try? FileManager.default.removeItem(at: parent)
            throw error
        }
    }

    func remove() {
        try? listener.closeAndRemove()
        try? directory.cleanupDirectoryIfCreated()
        try? FileManager.default.removeItem(at: parent)
    }
}

let localAuthenticator = NetworkHelperServerPeerAuthenticator { channel, expectedProcessID in
    let actual = try NetworkHelperPeerSecurity.validateSameUser(connectionDescriptor: channel)
    guard actual == expectedProcessID else { throw NetworkHelperCodeIdentityError.processMismatch }
}

func sendLocal(_ target: NetworkHelperSocketHandoffTarget, dataDescriptor: Int32, to channel: Int32) throws {
    try NetworkHelperSocketHandoff.send(
        target: target, dataDescriptor: dataDescriptor, toDaemon: channel,
        by: NetworkHelperConnectionHandler.monotonicMilliseconds() + 2_000
    ) {
        guard try NetworkHelperPeerSecurity.validateSameUser(connectionDescriptor: $0) == getpid() else {
            throw NetworkHelperCodeIdentityError.processMismatch
        }
    }
}

private func exchange(
    _ target: NetworkHelperSocketHandoffTarget, dataDescriptor: Int32, queue: NetworkHelperSocketHandoffQueue,
    authorize: @escaping @Sendable (NetworkHelperSocketHandoffTarget) throws -> Void
) async throws -> (sent: Result<Void, any Error>, received: Result<Void, any Error>) {
    defer { Darwin.close(dataDescriptor) }
    let channel = try socketPair()
    defer { Darwin.close(channel.peer) }
    let helperPID = getpid()
    let receiver = Task.detached {
        defer { Darwin.close(channel.transfer) }
        return Result {
            try NetworkHelperSocketHandoff.receive(
                fromHelper: channel.transfer, helperPID: helperPID, into: queue,
                authenticator: localAuthenticator, authorize: authorize
            )
        }
    }
    let sent = Result { try sendLocal(target, dataDescriptor: dataDescriptor, to: channel.peer) }
    if case .failure = sent {
        _ = Darwin.shutdown(channel.peer, SHUT_WR)
    }
    return (sent, await receiver.value)
}

private func socketPair() throws -> (peer: Int32, transfer: Int32) {
    var pair: [Int32] = [-1, -1]
    guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
        throw NetworkHelperSocketHandoffError.invalidSocket
    }
    return (pair[0], pair[1])
}

private func connectedTCPPair(address value: String = "127.0.0.1") throws -> (peer: Int32, transfer: Int32, port: UInt16) {
    let listener = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
    guard listener >= 0 else { throw NetworkHelperSocketHandoffError.invalidSocket }
    defer { Darwin.close(listener) }

    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr(value)
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(listener, $0, length) }
    }
    guard bound == 0, Darwin.listen(listener, 1) == 0 else { throw NetworkHelperSocketHandoffError.invalidSocket }
    let named = withUnsafeMutablePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &length) }
    }
    guard named == 0 else { throw NetworkHelperSocketHandoffError.invalidSocket }

    let peer = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
    guard peer >= 0 else { throw NetworkHelperSocketHandoffError.invalidSocket }
    do {
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(peer, $0, length) }
        }
        guard connected == 0 else { throw NetworkHelperSocketHandoffError.invalidSocket }
        return (peer, try acceptChannel(listener), UInt16(bigEndian: address.sin_port))
    } catch {
        Darwin.close(peer)
        throw error
    }
}

private func acceptChannel(_ listener: Int32) throws -> Int32 {
    var ready = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
    guard Darwin.poll(&ready, 1, 2_000) == 1 else { throw NetworkHelperSocketHandoffError.timedOut }
    let descriptor = Darwin.accept(listener, nil, nil)
    guard descriptor >= 0 else { throw NetworkHelperSocketHandoffError.invalidSocket }
    return descriptor
}

private func sendByte(_ byte: UInt8, to descriptor: Int32) throws {
    var byte = byte
    guard Darwin.send(descriptor, &byte, 1, MSG_DONTWAIT) == 1 else {
        throw NetworkHelperSocketHandoffError.invalidSocket
    }
}

private func receiveByte(from descriptor: Int32) throws -> UInt8? {
    var ready = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
    guard Darwin.poll(&ready, 1, 2_000) == 1 else { throw NetworkHelperSocketHandoffError.timedOut }
    var byte: UInt8 = 0
    switch Darwin.recv(descriptor, &byte, 1, MSG_DONTWAIT) {
    case 0: return nil
    case 1: return byte
    default: throw NetworkHelperSocketHandoffError.invalidSocket
    }
}
