import Synchronization
import XCTest

@testable import HostwrightCluster

final class ClusterNodeListenerPolicyTests: XCTestCase {
    func testBindRequiresAnExplicitAddressOnTheNamedInterface() throws {
        let policy = try makePolicy()
        let binding = try policy.resolvedBindInterface()
        XCTAssertEqual(binding.interfaceName, "lo0")
        XCTAssertEqual(binding.address, "127.0.0.1")
        XCTAssertThrowsError(try makePolicy(interface: "hwtest404").resolvedBindInterface()) {
            XCTAssertEqual($0 as? ClusterNodeListenerError, .interfaceUnavailable)
        }
        XCTAssertThrowsError(try makePolicy(address: "0.0.0.0")) {
            XCTAssertEqual($0 as? ClusterNodeListenerError, .invalidConfiguration)
        }
    }

    func testAdmissionAppliesCIDRAndRateLimitsToCanonicalPeerAddresses() async throws {
        let admission = ClusterNodeListenerAdmission(policy: try makePolicy())
        let now = ContinuousClock.now
        try await expect(.addressDenied) {
            try await admission.beginHandshake(peerAddress: "192.0.2.1", now: now)
        }

        let first = try await admission.beginHandshake(peerAddress: "127.0.0.1", now: now)
        try await expect(.capacityExceeded) {
            try await admission.beginHandshake(peerAddress: "127.0.0.2", now: now)
        }
        try await admission.authenticated(first, now: now)
        let second = try await admission.beginHandshake(peerAddress: "::ffff:127.0.0.1", now: now)
        await admission.closed(second)
        try await expect(.rateLimited) {
            try await admission.beginHandshake(peerAddress: "127.0.0.1", now: now)
        }
        let separate = try await admission.beginHandshake(peerAddress: "127.0.0.2", now: now)
        await admission.closed(separate)
        await admission.closed(first)
        _ = try await admission.beginHandshake(peerAddress: "127.0.0.1", now: now + .seconds(60))
    }

    func testHandshakeAndIdleDeadlinesRejectAtTheBoundary() async throws {
        let admission = ClusterNodeListenerAdmission(policy: try makePolicy())
        let now = ContinuousClock.now
        let stalled = try await admission.beginHandshake(peerAddress: "127.0.0.1", now: now)
        do {
            try await admission.authenticated(stalled, now: now + .seconds(1))
            XCTFail("The handshake expired before authentication")
        } catch ClusterNodeListenerError.handshakeExpired {}
        await admission.closed(stalled)

        let active = try await admission.beginHandshake(peerAddress: "127.0.0.1", now: now)
        try await admission.authenticated(active, now: now)
        try await admission.recordActivity(active, now: now + .seconds(5))
        let beforeIdleDeadline = await admission.expiredConnections(now: now + .seconds(14))
        let atIdleDeadline = await admission.expiredConnections(now: now + .seconds(15))
        XCTAssertTrue(beforeIdleDeadline.isEmpty)
        XCTAssertEqual(atIdleDeadline, [active])
        do {
            try await admission.recordActivity(active, now: now + .seconds(15))
            XCTFail("Activity cannot revive an expired connection")
        } catch ClusterNodeListenerError.staleConnection {}
    }

    func testDeniedAndShutdownConnectionsCancelTheirTransportExactlyOnce() async throws {
        let admission = ClusterNodeListenerAdmission(policy: try makePolicy())
        let denied = Mutex(0)
        try await expect(.addressDenied) {
            try await admission.acceptConnection(peerAddress: "192.0.2.1") {
                denied.withLock { $0 += 1 }
            }
        }
        XCTAssertEqual(denied.withLock { $0 }, 1)

        let accepted = Mutex(0)
        let connection = try await admission.acceptConnection(peerAddress: "127.0.0.1") {
            accepted.withLock { $0 += 1 }
        }
        try await admission.authenticated(connection)
        await admission.shutdown()
        await admission.closed(connection)
        await admission.shutdown()
        XCTAssertEqual(accepted.withLock { $0 }, 1)

        try await expect(.staleConnection) {
            try await admission.acceptConnection(peerAddress: "127.0.0.1") {
                denied.withLock { $0 += 1 }
            }
        }
        XCTAssertEqual(denied.withLock { $0 }, 2)
    }

    private func makePolicy(interface: String = "lo0", address: String = "127.0.0.1") throws -> ClusterNodeListenerPolicy {
        try ClusterNodeListenerPolicy(
            interface: interface, address: address, port: 8443, allowedPeerCIDRs: ["127.0.0.0/24"],
            handshakeTimeoutSeconds: 1, idleTimeoutSeconds: 10,
            maximumConnections: 2, maximumPendingHandshakes: 1, handshakesPerMinutePerAddress: 2
        )
    }

    private func expect(_ expected: ClusterNodeListenerError, during operation: () async throws -> UUID) async throws {
        do {
            _ = try await operation()
            XCTFail("Admission accepted a connection expected to fail with \(expected)")
        } catch let error as ClusterNodeListenerError {
            XCTAssertEqual(error, expected)
        }
    }
}
