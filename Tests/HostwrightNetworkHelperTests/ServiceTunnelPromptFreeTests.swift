import Dispatch
import Foundation
import HostwrightNetworking
@preconcurrency import Network
import XCTest

@testable import HostwrightNetworkHelperCore

final class ServiceTunnelPromptFreeTests: XCTestCase {
    private static let timeout: Int64 = 5_000

    func testServerFirstStreamKeepsReverseDirectionOpenAfterHalfClose() throws {
        let application = try makeTCPPair()
        defer {
            application.client.cancel()
            application.server.cancel()
        }
        let wire = try makeTCPPair()
        defer {
            wire.client.cancel()
            wire.server.cancel()
        }
        let route = try makeRoute()
        let tunnel = HostwrightServiceTunnelConnection(route: route, transport: .direct, connection: wire.client)
        let peer = HostwrightServiceTunnelConnection(route: route, transport: .direct, connection: wire.server)
        let queue = DispatchQueue(label: "dev.hostwright.tests.service-tunnel", attributes: .concurrent)
        let finished = DispatchSemaphore(value: 0)
        HostwrightTunnelForwarding(socket: application.server, tunnel: tunnel).start(on: queue) {
            finished.signal()
        }

        let greeting = Data("server ready\n".utf8)
        try peer.send(channel: 1, payload: greeting, deadlineUnixMilliseconds: deadline())
        XCTAssertEqual(try read(greeting.count, from: application.client), greeting)

        let body = Data((0..<210_000).map { UInt8(truncatingIfNeeded: $0) })
        let sender = application.client
        let writeFinished = DispatchSemaphore(value: 0)
        let writeSucceeded = NetworkHelperLockedValue(false)
        queue.async {
            let wrote = sender.send(body, timeoutMilliseconds: Self.timeout)
                && sender.finishSending(timeoutMilliseconds: Self.timeout)
            writeSucceeded.update { $0 = wrote }
            writeFinished.signal()
        }

        let receiveDeadline = deadline()
        var received = Data()
        var sequence: UInt64 = 0
        while let frame = try peer.receive(deadlineUnixMilliseconds: receiveDeadline, drainAsEnd: false) {
            sequence += 1
            XCTAssertEqual(frame.channel, 1)
            XCTAssertEqual(frame.sequence, sequence)
            received.append(frame.payload)
            guard received.count <= body.count else {
                return XCTFail("The tunnel forwarded extra bytes.")
            }
        }
        XCTAssertEqual(writeFinished.wait(timeout: .now() + .seconds(5)), .success)
        XCTAssertTrue(writeSucceeded.read())
        XCTAssertGreaterThan(sequence, 1)
        XCTAssertEqual(received, body)

        let trailer = Data("received 210000 bytes\n".utf8)
        try peer.send(channel: 1, payload: trailer, deadlineUnixMilliseconds: deadline())
        try peer.finishSending(deadlineUnixMilliseconds: deadline())
        XCTAssertEqual(try read(trailer.count, from: application.client), trailer)
        guard case .end = application.client.read(maximumLength: 1, timeoutMilliseconds: Self.timeout) else {
            return XCTFail("The application did not receive EOF after the trailer.")
        }
        XCTAssertEqual(finished.wait(timeout: .now() + .seconds(5)), .success)
    }

    func testByteAndFrameBackpressureRefuseWritesAndReleaseCapacity() throws {
        let wire = try makeTCPPair()
        defer {
            wire.client.cancel()
            wire.server.cancel()
        }
        let route = try makeRoute()
        let tunnel = HostwrightServiceTunnelConnection(route: route, transport: .direct, connection: wire.client)
        let peer = HostwrightServiceTunnelConnection(route: route, transport: .direct, connection: wire.server)
        let payload = Data([0x41])
        let byteLimit = HostwrightServiceTunnelConnection.maximumOutstandingBytes
        let frameLimit = HostwrightServiceTunnelConnection.maximumOutstandingFrames

        XCTAssertEqual(byteLimit, 1_048_576)
        XCTAssertEqual(frameLimit, 128)
        try tunnel.reserve(byteLimit)
        XCTAssertThrowsError(try tunnel.send(channel: 1, payload: payload, deadlineUnixMilliseconds: deadline())) {
            XCTAssertEqual($0 as? HostwrightTunnelSocketError, .backpressure)
        }
        tunnel.release(byteLimit)

        for _ in 0..<frameLimit {
            try tunnel.reserve(1)
        }
        XCTAssertThrowsError(try tunnel.send(channel: 1, payload: payload, deadlineUnixMilliseconds: deadline())) {
            XCTAssertEqual($0 as? HostwrightTunnelSocketError, .backpressure)
        }
        for _ in 0..<frameLimit {
            tunnel.release(1)
        }

        let sent = try tunnel.send(channel: 1, payload: payload, deadlineUnixMilliseconds: deadline())
        let received = try XCTUnwrap(peer.receive(deadlineUnixMilliseconds: deadline()))
        XCTAssertEqual(sent.sequence, 1)
        XCTAssertEqual(received, sent)
        try tunnel.reserve(byteLimit)
        tunnel.release(byteLimit)
    }

    private func makeTCPPair() throws -> (client: NetworkHelperTLSConnection, server: NetworkHelperTLSConnection) {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        defer { listener.cancel() }
        let ready = DispatchSemaphore(value: 0)
        let accepted = DispatchSemaphore(value: 0)
        let server = NetworkHelperLockedValue<NetworkHelperTLSConnection?>(nil)
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
        }
        listener.newConnectionHandler = { connection in
            let received = NetworkHelperTLSConnection(connection: connection, label: "tunnel-test-server")
            if received.start(timeoutMilliseconds: Self.timeout) {
                server.update { $0 = received }
            }
            accepted.signal()
        }
        listener.start(queue: DispatchQueue(label: "dev.hostwright.tests.service-tunnel.tcp"))
        guard ready.wait(timeout: .now() + .seconds(5)) == .success else {
            throw HostwrightTunnelSocketError.connectionFailed
        }
        let port = try XCTUnwrap(listener.port)
        let client = NetworkHelperTLSConnection(
            connection: NWConnection(host: "127.0.0.1", port: port, using: .tcp), label: "tunnel-test-client"
        )
        guard client.start(timeoutMilliseconds: Self.timeout),
              accepted.wait(timeout: .now() + .seconds(5)) == .success,
              let connection = server.read() else {
            client.cancel()
            server.read()?.cancel()
            throw HostwrightTunnelSocketError.connectionFailed
        }
        return (client, connection)
    }

    private func read(_ count: Int, from connection: NetworkHelperTLSConnection) throws -> Data {
        var result = Data()
        let end = deadline()
        while result.count < count {
            let remaining = end - HostwrightServiceTunnelConnection.nowMilliseconds()
            guard case .data(let bytes) = connection.read(maximumLength: count - result.count, timeoutMilliseconds: remaining) else {
                throw HostwrightTunnelSocketError.connectionFailed
            }
            result.append(bytes)
        }
        return result
    }

    private func makeRoute() throws -> HostwrightTunnelRoute {
        try HostwrightTunnelRoute(
            routeUUID: "11111111-1111-4111-8111-111111111111",
            projectUUID: "22222222-2222-4222-8222-222222222222",
            peerUUID: "33333333-3333-4333-8333-333333333333",
            generation: 1,
            providerID: "apple-container-cli",
            providerGeneration: 1,
            fencingToken: "44444444-4444-4444-8444-444444444444",
            operationGroupID: "55555555-5555-4555-8555-555555555555",
            desiredSHA256: String(repeating: "a", count: 64),
            authenticatedEndpoints: [try HostwrightTunnelEndpoint(host: "127.0.0.1", port: 9443)]
        )
    }

    private func deadline() -> Int64 {
        HostwrightServiceTunnelConnection.nowMilliseconds() + Self.timeout
    }
}
