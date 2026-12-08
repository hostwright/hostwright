import Foundation
import Network
import Security
import XCTest

@testable import HostwrightCluster
import HostwrightState

final class ClusterQUICLinkTests: XCTestCase {
    func testEnrolledHeartbeatReusesTheAuthenticatedWorkerLink() async throws {
        try await withCredentials { credentials in
            try await withLoopbackPeers(credentials) { control, worker in
                let epoch = ClusterMembershipEpoch(2)
                let nodeID = try XCTUnwrap(UUID(uuidString: credentials.server.localIdentity.certificateIdentity.nodeID.rawValue))
                let observedAt = ISO8601DateFormatter().string(from: Date())
                let capacity = try ClusterNodeCapacityReport(
                    capacity: SchedulerNodeCapacitySnapshot(
                        nodeID: nodeID, capacity: .init(["cpu": 4, "memory": 4_000_000_000]),
                        generation: 1, observedAt: observedAt
                    ),
                    pressure: SchedulerHostPressureRecord(
                        nodeID: nodeID, posture: .init(), generation: 1, observedAt: observedAt,
                        evidenceDigest: String(repeating: "a", count: 64),
                        policyState: SchedulerHostPressurePolicyState(
                            version: 1, reasonCodes: [.allowed],
                            nextHysteresisState: SchedulerHostPressureHysteresisState(
                                posture: .allowed, consecutiveClearObservations: 0, version: 1
                            )
                        )
                    )
                )
                async let serving: Void = ClusterEnrolledHeartbeat.serve(
                    on: worker, timeout: .seconds(5),
                    authorityForEpoch: { proposed in
                        XCTAssertEqual(proposed, epoch)
                        return try workerSessionAuthority(for: worker, lifecycle: credentials.lifecycle, membershipEpoch: proposed)
                    }, sample: { capacity }
                )
                let session = try await ClusterEnrolledHeartbeat.establishControl(
                    on: control, controlIdentity: credentials.client.localIdentity, membershipEpoch: epoch,
                    timeout: .seconds(5)
                )
                defer { session.cancel() }
                let first = try await session.readCapacity(timeout: .seconds(5))
                let second = try await session.readCapacity(timeout: .seconds(5))
                session.cancel()
                try await serving
                XCTAssertEqual(session.worker.certificateSHA256, credentials.server.localIdentity.certificateSHA256)
                XCTAssertEqual(first.capacity, capacity.capacity)
                XCTAssertEqual(first.pressure, capacity.pressure)
                XCTAssertEqual(second, first)
            }
        }
    }

    func testEnrolledHandshakeRejectsWrongMembershipEpoch() async throws {
        try await withCredentials { credentials in
            try await withLoopbackPeers(credentials) { control, worker in
                let authority = try workerSessionAuthority(for: worker, lifecycle: credentials.lifecycle)
                let workerTask = Task {
                    try await ClusterEnrolledLinkHandshake.acceptWorker(on: worker, authority: authority, timeout: .seconds(2))
                }
                defer { workerTask.cancel() }
                do {
                    try await ClusterEnrolledLinkHandshake.authenticateControl(
                        on: control, identity: credentials.client.localIdentity, membershipEpoch: ClusterMembershipEpoch(2),
                        timeout: .seconds(2)
                    )
                    XCTFail("A control endpoint must verify its expected membership epoch")
                } catch {
                    XCTAssertEqual(error as? ClusterEnrolledLinkError, .unauthorizedPeer)
                }
                do {
                    _ = try await workerTask.value
                    XCTFail("No session may be admitted without a matching proof and FIN")
                } catch {}
            }
        }
    }

    func testEnrolledHandshakeAuthenticatesTheTLSKeyAndRevalidatesEpoch() async throws {
        try await withCredentials { credentials in
            try await withLoopbackPeers(credentials) { control, worker in
                let authority = try workerSessionAuthority(for: worker, lifecycle: credentials.lifecycle)
                async let verification = ClusterEnrolledLinkHandshake.acceptWorker(on: worker, authority: authority, timeout: .seconds(5))
                try await ClusterEnrolledLinkHandshake.authenticateControl(
                    on: control, identity: credentials.client.localIdentity, membershipEpoch: .initial, timeout: .seconds(5)
                )
                let session = try await verification
                let verified = try await session.verifiedControlPeerAndHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
                XCTAssertEqual(verified.peer.certificateSHA256, credentials.client.localIdentity.certificateSHA256)
                XCTAssertEqual(verified.handoff.membershipEpoch, .initial)
                try authority.advanceMembershipEpoch(to: ClusterMembershipEpoch(2))
                do {
                    _ = try await session.verifiedHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
                    XCTFail("An earlier epoch must lose access to the live session")
                } catch {
                    XCTAssertEqual(error as? ClusterNodeAgentTransportSecurityError, .handoffAuthorizationFailed(.sessionFenced))
                }
                try await session.close()
            }
        }
    }

    func testFrameDecoderRequiresAnExactBoundedPayload() throws {
        let valid = Data([0, 0, 0, 2, 5, 6])
        XCTAssertEqual(try ClusterLinkFrame.decodeSingleFrame(valid, limit: 2), Data([5, 6]))
        let malformed: [(Data, Int, ClusterLinkFrameError)] = [
            (valid, 1, .invalidLength),
            (valid + Data([0]), 2, .extraBytes),
            (valid.dropLast(), 2, .truncated),
            (Data([0, 0, 0, 0]), 2, .invalidLength),
            (valid, 0, .invalidLimit)
        ]
        for (input, limit, error) in malformed {
            XCTAssertThrowsError(try ClusterLinkFrame.decodeSingleFrame(input, limit: limit)) {
                XCTAssertEqual($0 as? ClusterLinkFrameError, error)
            }
        }
    }

    func testMalformedFramesCloseOnlyTheirStream() async throws {
        try await withCredentials { credentials in
            try await withLoopbackPeers(credentials) { control, worker in
                try await withQUICTimeout(.seconds(5)) {
                    let cases: [(Data, ClusterLinkFrameError)] = [
                        (Data([0, 0]), .truncated),
                        (Data([0, 0, 0, 3, 1, 2]), .truncated),
                        (Data([0, 0, 0, 17]), .invalidLength)
                    ]
                    for (bytes, expected) in cases {
                        let outgoing = try await control.openStream()
                        let incoming = try await nextStream(on: worker)
                        defer { outgoing.cancel(); incoming.cancel() }
                        try await outgoing.send(bytes)
                        try await outgoing.finishSending()
                        do {
                            _ = try await incoming.receiveFrame(maximumPayloadBytes: 16)
                            XCTFail("Malformed frame was accepted")
                        } catch let error as ClusterLinkFrameError {
                            XCTAssertEqual(error, expected)
                        }
                    }
                    let reverse = try await worker.openStream()
                    let accepted = try await nextStream(on: control)
                    defer { reverse.cancel(); accepted.cancel() }
                    let payload = Data("link remains available".utf8)
                    try await reverse.sendFrame(payload)
                    let received = try await accepted.receiveFrame()
                    XCTAssertEqual(received, payload)
                }
            }
        }
    }

    func testFramedStreamExchangesChunkedPayloadsAndEndsCleanly() async throws {
        try await withCredentials { credentials in
            try await withLoopbackPeers(credentials) { control, worker in
                try await withQUICTimeout(.seconds(5)) {
                    let initiator = try await control.openStream(priority: .bulk)
                    let responder = try await nextStream(on: worker)
                    defer { initiator.cancel(); responder.cancel() }
                    let payload = Data(repeating: 0x5a, count: 5 * ClusterQUICStream.maximumChunkBytes + 1)
                    let response = Data("chunked frame accepted".utf8)
                    try await responder.sendFrame(response)
                    let first = try await initiator.receiveFrame()
                    XCTAssertEqual(first, response)
                    async let sent: Void = initiator.sendFrame(payload, maximumPayloadBytes: payload.count, priority: .bulk)
                    let received = try await responder.receiveFrame(maximumPayloadBytes: payload.count)
                    XCTAssertEqual(received, payload)
                    try await sent
                    try await initiator.finishSending()
                    let end = try await responder.receiveFrame()
                    XCTAssertNil(end)
                    try await responder.finishSending()
                    let reverseEnd = try await initiator.receiveFrame()
                    XCTAssertNil(reverseEnd)
                }
            }
        }
    }

    func testLoopbackMutualTLSAndBoundedStreamsInBothDirections() async throws {
        try await withCredentials { credentials in
            try await withLoopbackPeers(credentials) { control, worker in
                guard case .server(let server) = control.authenticatedPeer,
                      case .client(let client) = worker.authenticatedPeer else {
                    return XCTFail("Both ends must expose the observed certificate roles")
                }
                XCTAssertEqual(server.identity, credentials.server.localIdentity.certificateIdentity)
                XCTAssertEqual(server.certificateSHA256, credentials.server.localIdentity.certificateSHA256)
                XCTAssertEqual(client.peer.identity, credentials.client.localIdentity.certificateIdentity)
                XCTAssertEqual(client.peer.certificateSHA256, credentials.client.localIdentity.certificateSHA256)

                for adapter in [credentials.client, credentials.server] {
                    var key: SecKey?
                    XCTAssertEqual(SecIdentityCopyPrivateKey(adapter.localIdentity.securityIdentity, &key), errSecSuccess)
                    XCTAssertNil(SecKeyCopyExternalRepresentation(try XCTUnwrap(key), nil))
                }
                for (initiator, receiver) in [(control, worker), (worker, control)] {
                    try await withQUICTimeout(.seconds(5)) {
                        let outgoing = try await initiator.openStream()
                        defer { outgoing.cancel() }
                        do {
                            try await outgoing.send(Data(count: ClusterQUICStream.maximumChunkBytes + 1))
                            XCTFail("Oversized writes must be refused before reaching the peer")
                        } catch ClusterQUICLinkError.invalidChunkSize {}
                        let incoming = try await nextStream(on: receiver)
                        defer { incoming.cancel() }
                        try await echo(Data([1, 2, 3]), outgoing: outgoing, incoming: incoming)
                    }
                }
            }
        }
    }

    func testConcurrentBulkStreamsLeaveControlCapacityInBothDirections() async throws {
        try await withCredentials { credentials in
            try await withLoopbackPeers(credentials) { control, worker in
                for (initiator, receiver) in [(control, worker), (worker, control)] {
                    try await withQUICTimeout(.seconds(5)) {
                        var bulkStreams: [(ClusterQUICStream, ClusterQUICStream)] = []
                        defer {
                            for (outgoing, incoming) in bulkStreams {
                                outgoing.cancel()
                                incoming.cancel()
                            }
                        }
                        for _ in 0..<3 {
                            let outgoing = try await initiator.openStream(priority: .bulk)
                            let incoming = try await nextStream(on: receiver)
                            bulkStreams.append((outgoing, incoming))
                        }
                        do {
                            let unexpected = try await initiator.openStream(priority: .bulk)
                            unexpected.cancel()
                            XCTFail("Bulk traffic consumed the reserved control stream")
                        } catch ClusterQUICLinkError.streamLimit {}

                        let request = try await initiator.openStream(priority: .control)
                        let responder = try await nextStream(on: receiver)
                        defer { request.cancel(); responder.cancel() }
                        try await echo(Data("heartbeat".utf8), outgoing: request, incoming: responder)
                        for (outgoing, incoming) in bulkStreams {
                            try await outgoing.send(Data([0xB0]), priority: .bulk)
                            let payload = try await incoming.receive(maximumBytes: 1)
                            XCTAssertEqual(payload, Data([0xB0]))
                        }
                    }
                }
            }
        }
    }

    func testStreamCreditsReturnAfterGracefulClosureAndCancellationKeepsLinkOpen() async throws {
        try await withCredentials { credentials in
            try await withLoopbackPeers(credentials) { control, worker in
                try await withQUICTimeout(.seconds(5)) {
                    let cancelled = try await control.openStream()
                    let peer = try await nextStream(on: worker)
                    try await cancelled.send(Data([1]))
                    let received = try await peer.receive()
                    XCTAssertEqual(received, Data([1]))
                    try await peer.send(Data([2]))
                    let acknowledgment = try await cancelled.receive()
                    XCTAssertEqual(acknowledgment, Data([2]))

                    cancelled.cancel()
                    do {
                        _ = try await peer.receive()
                        XCTFail("The peer must observe cancellation")
                    } catch let error as ClusterQUICLinkError {
                        XCTAssertEqual(error, .closed)
                    } catch is NWError {}
                    peer.cancel()

                    var finished: [(ClusterQUICStream, ClusterQUICStream)] = []
                    for index in 0..<12 {
                        let outgoing = try await control.openStream()
                        let incoming = try await nextStream(on: worker)
                        try await echo(Data([UInt8(index)]), outgoing: outgoing, incoming: incoming)
                        finished.append((outgoing, incoming))
                    }
                    withExtendedLifetime(finished) {}

                    let outgoing = try await control.openStream()
                    let incoming = try await nextStream(on: worker)
                    control.cancel()
                    do {
                        _ = try await outgoing.receive()
                        XCTFail("The established stream must close with the connection")
                    } catch ClusterQUICLinkError.closed {}
                    incoming.cancel()
                }
            }
        }
    }

    func testListenerShutdownDrainsRetainedGroupBeforeRebindingSamePort() async throws {
        try await withCredentials { credentials in
            let (listener, port) = try await ClusterQUICListener.listenLoopbackForTests(adapter: credentials.server)
            defer { listener.cancel() }
            async let accepting = withQUICTimeout(.seconds(5)) {
                var links = listener.links.makeAsyncIterator()
                let next = await links.next()
                return try XCTUnwrap(next)
            }
            let control = try await ClusterQUICLink.connect(host: "127.0.0.1", port: port, adapter: credentials.client)
            defer { control.cancel() }
            let worker = try await accepting
            let gracefulOutgoing = try await control.openStream()
            let gracefulIncoming = try await withQUICTimeout(.seconds(5)) { try await nextStream(on: worker) }
            try await withQUICTimeout(.seconds(5)) {
                try await echo(Data([1]), outgoing: gracefulOutgoing, incoming: gracefulIncoming)
                try await gracefulIncoming.shutdown()
                try await gracefulOutgoing.shutdown()
            }
            let outgoing = try await control.openStream()
            let incoming = try await withQUICTimeout(.seconds(5)) { try await nextStream(on: worker) }
            defer { outgoing.cancel(); incoming.cancel() }

            await listener.shutdown()
            do {
                _ = try await withQUICTimeout(.seconds(2)) { try await worker.openStream() }
                XCTFail("The prior accepted group must close before the listener releases its port")
            } catch ClusterQUICLinkError.closed {}

            let policy = try ClusterNodeListenerPolicy(
                interface: "lo0", address: "127.0.0.1", port: port, allowedPeerCIDRs: ["127.0.0.1/32"]
            )
            let replacement = try await ClusterQUICListener.listen(policy: policy, adapter: credentials.server)
            defer { replacement.cancel() }
            async let replacementAccepting = withQUICTimeout(.seconds(5)) {
                var links = replacement.links.makeAsyncIterator()
                let next = await links.next()
                return try XCTUnwrap(next)
            }
            let secondControl = try await ClusterQUICLink.connect(host: "127.0.0.1", port: port, adapter: credentials.client)
            defer { secondControl.cancel() }
            let secondWorker = try await replacementAccepting
            guard case .client(let peer) = secondWorker.authenticatedPeer else {
                return XCTFail("The replacement listener must authenticate the control's expected TLS role")
            }
            XCTAssertEqual(peer.peer.certificateSHA256, credentials.client.localIdentity.certificateSHA256)
            withExtendedLifetime(worker) {}
        }
    }

    func testWorkerCIDRPolicyRejectsLoopbackOutsideAllowlist() async throws {
        try await withCredentials { credentials in
            let (listener, port) = try await ClusterQUICListener.listenLoopbackForTests(
                adapter: credentials.server, allowedPeerCIDRs: ["192.0.2.1/32"]
            )
            defer { listener.cancel() }
            try await assertWorkerRefuses(
                listener: listener, port: port, client: credentials.client, requireDialFailure: true
            )
        }
    }

    func testWorkerDoesNotOfferLinkForUnexpectedAuthenticatedNode() async throws {
        try await withCredentials { credentials in
            let (listener, port) = try await ClusterQUICListener.listenLoopbackForTests(
                adapter: credentials.serverExpectingDifferentNode
            )
            defer { listener.cancel() }
            try await assertWorkerRefuses(
                listener: listener, port: port, client: credentials.client, requireDialFailure: false
            )
        }
    }

    func testEndpointsRequireTheConfiguredTLSRole() async throws {
        try await withCredentials { credentials in
            do {
                let link = try await ClusterQUICLink.connect(
                    host: "127.0.0.1", port: 1, adapter: credentials.server
                )
                link.cancel()
                XCTFail("The worker role must not dial as control")
            } catch ClusterQUICLinkError.invalidRole {}
            do {
                let (listener, _) = try await ClusterQUICListener.listenLoopbackForTests(adapter: credentials.client)
                listener.cancel()
                XCTFail("The control role must not listen as a worker")
            } catch ClusterQUICLinkError.invalidRole {}
        }
    }
}

private func workerSessionAuthority(
    for link: ClusterQUICLink, lifecycle: ClusterCertificateLifecycle, membershipEpoch: ClusterMembershipEpoch = .initial
) throws -> ClusterSessionAuthority {
    guard case .client(let peer) = link.authenticatedPeer else { throw ClusterEnrolledLinkError.unauthorizedPeer }
    return try ClusterSessionAuthority(
        clusterID: peer.peer.identity.clusterID, nodeID: peer.peer.identity.nodeID,
        membershipEpoch: membershipEpoch,
        credentials: ClusterSessionCredentialCatalog([peer.sessionCredential]), credentialGenerationAuthorizer: lifecycle
    )
}

private func nextStream(on link: ClusterQUICLink) async throws -> ClusterQUICStream {
    var streams = link.inboundStreams.makeAsyncIterator()
    let stream = await streams.next()
    return try XCTUnwrap(stream)
}

private func echo(_ bytes: Data, outgoing: ClusterQUICStream, incoming: ClusterQUICStream) async throws {
    try await outgoing.send(bytes)
    try await outgoing.finishSending()
    let request = try await incoming.receive(minimumBytes: bytes.count, maximumBytes: bytes.count)
    let requestFIN = try await incoming.receive()
    XCTAssertEqual(request, bytes)
    XCTAssertNil(requestFIN)
    try await incoming.send(try XCTUnwrap(request))
    try await incoming.finishSending()
    let reply = try await outgoing.receive(minimumBytes: bytes.count, maximumBytes: bytes.count)
    let replyFIN = try await outgoing.receive()
    XCTAssertEqual(reply, bytes)
    XCTAssertNil(replyFIN)
}

private func assertWorkerRefuses(
    listener: ClusterQUICListener, port: UInt16,
    client: ClusterNodeAgentTransportSecurityAdapter, requireDialFailure: Bool
) async throws {
    async let workerOfferedLink: Bool = {
        do {
            return try await withQUICTimeout(.seconds(2)) {
                var links = listener.links.makeAsyncIterator()
                let link = await links.next()
                link?.cancel()
                return link != nil
            }
        } catch ClusterQUICLinkError.timedOut {
            return false
        }
    }()

    let dialed: ClusterQUICLink?
    do {
        dialed = try await ClusterQUICLink.connect(
            host: "127.0.0.1", port: port, adapter: client, handshakeTimeout: .seconds(1)
        )
    } catch ClusterQUICLinkError.timedOut {
        dialed = nil
    } catch ClusterQUICLinkError.closed {
        dialed = nil
    } catch is NWError {
        dialed = nil
    }
    defer { dialed?.cancel() }
    let offered = try await workerOfferedLink
    XCTAssertFalse(offered)
    if requireDialFailure { XCTAssertNil(dialed) }
}

private func withLoopbackPeers(
    _ credentials: Credentials,
    _ operation: (ClusterQUICLink, ClusterQUICLink) async throws -> Void
) async throws {
    let (listener, port) = try await ClusterQUICListener.listenLoopbackForTests(adapter: credentials.server)
    defer { listener.cancel() }
    async let accepted = withQUICTimeout(.seconds(5)) {
        var links = listener.links.makeAsyncIterator()
        let accepted = await links.next()
        return try XCTUnwrap(accepted)
    }
    let control = try await ClusterQUICLink.connect(host: "127.0.0.1", port: port, adapter: credentials.client)
    defer { control.cancel() }
    let worker = try await accepted
    defer { worker.cancel() }
    try await operation(control, worker)
}

private func withCredentials(_ operation: (Credentials) async throws -> Void) async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
        "hostwright-quic-link-\(UUID().uuidString)", isDirectory: true
    )
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: folder) }

    let password = Data(UUID().uuidString.utf8)
    var created: SecKeychain?
    let status = folder.appendingPathComponent("isolated.keychain-db").path.withCString { path in
        password.withUnsafeBytes { bytes in
            SecKeychainCreate(path, UInt32(bytes.count), bytes.baseAddress, false, nil, &created)
        }
    }
    XCTAssertEqual(status, errSecSuccess)
    let keychain = try XCTUnwrap(created)
    defer { SecKeychainDelete(keychain) }
    let unlock = password.withUnsafeBytes { bytes in
        SecKeychainUnlock(keychain, UInt32(bytes.count), bytes.baseAddress, true)
    }
    XCTAssertEqual(unlock, errSecSuccess)
    try await operation(Credentials(root: folder, keychain: keychain))
}

private struct Credentials {
    let lifecycle: ClusterCertificateLifecycle
    let client: ClusterNodeAgentTransportSecurityAdapter
    let server: ClusterNodeAgentTransportSecurityAdapter
    let serverExpectingDifferentNode: ClusterNodeAgentTransportSecurityAdapter

    init(root: URL, keychain: SecKeychain) throws {
        let date = Date()
        let now = UInt64(date.timeIntervalSince1970 * 1_000)
        let clusterID = ClusterID(uuid: UUID())
        let nodeID = ClusterNodeID(uuid: UUID())
        lifecycle = try ClusterCertificateLifecycle(
            metadataDirectory: root.appendingPathComponent("metadata", isDirectory: true), keychain: keychain
        )
        let metadata = try lifecycle.bootstrap(
            clusterID: clusterID, nodeID: nodeID, roles: [.nodeAgentClient, .nodeAgentServer],
            authorityValidity: 86_400, leafValidity: 3_600, now: date
        )
        let clientIdentity = try lifecycle.identity(role: .nodeAgentClient, now: date)
        let serverIdentity = try lifecycle.identity(role: .nodeAgentServer, now: date)
        let bundle = try metadata.trustBundle()
        client = try ClusterNodeAgentTransportSecurityAdapter(
            side: .client, clusterID: clusterID, localNodeID: nodeID, peerNodeID: nodeID,
            peerGeneration: metadata.currentGeneration, localIdentity: clientIdentity,
            trustBundle: bundle, nowMilliseconds: now
        )
        server = try ClusterNodeAgentTransportSecurityAdapter(
            side: .server, clusterID: clusterID, localNodeID: nodeID, peerNodeID: nodeID,
            peerGeneration: metadata.currentGeneration, localIdentity: serverIdentity,
            trustBundle: bundle, nowMilliseconds: now
        )
        serverExpectingDifferentNode = try ClusterNodeAgentTransportSecurityAdapter(
            side: .server, clusterID: clusterID, localNodeID: nodeID, peerNodeID: ClusterNodeID(uuid: UUID()),
            peerGeneration: metadata.currentGeneration, localIdentity: serverIdentity,
            trustBundle: bundle, nowMilliseconds: now
        )
    }
}
