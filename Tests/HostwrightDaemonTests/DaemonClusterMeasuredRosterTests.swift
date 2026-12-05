import Darwin
import Foundation
import Network
import XCTest

import HostwrightCLI
@testable import HostwrightCluster
import HostwrightClusterTestSupport
import HostwrightCommandTransport
import HostwrightControlPlane
import HostwrightControlSecurity
import HostwrightControlTransport
import HostwrightCore
import HostwrightObservability
@testable import HostwrightDaemon
import HostwrightPolicy
@testable import HostwrightState

final class DaemonClusterMeasuredRosterTests: XCTestCase {
    func testNativeWorkerMeasurementReachesAuthenticatedShowAndList() async throws {
        let requestedRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("hw-502-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: requestedRoot, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: requestedRoot) }
        let canonicalRoot = try XCTUnwrap(realpath(requestedRoot.path, nil))
        defer { free(canonicalRoot) }
        let root = URL(fileURLWithPath: String(cString: canonicalRoot), isDirectory: true)
        let controlStore = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        let workerStore = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        try controlStore.migrate()
        try workerStore.migrate()
        let fixture = try MeasuredWorkerLink(controlStore: controlStore)
        let roster = ClusterNodeRepository(store: controlStore)
        let cli = try MeasuredRosterControlCLI(root: root, store: controlStore, roster: roster)
        let show = ["node", "show", fixture.workerID.uuidString.lowercased(), "--json"]

        let unreported = try await cli.run(show, as: Show.self).node
        XCTAssertEqual(unreported.nodeUUID, fixture.workerID)
        XCTAssertEqual(unreported.capacityStatus, "unavailable")
        XCTAssertNil(unreported.capacity)

        try ClusterControlCapacitySampler(store: controlStore).sample()
        let received = try await fixture.ingestMeasurement(from: workerStore, into: controlStore)
        XCTAssertEqual(received.capacity.nodeID, fixture.workerID)
        XCTAssertEqual(received.pressure.nodeID, fixture.workerID)
        XCTAssertGreaterThan(received.capacity.capacity["cpu"], 0)
        XCTAssertGreaterThan(received.capacity.capacity["memory"], 0)
        XCTAssertEqual(try workerStore.schedulerAdmissions.nodeCapacity(nodeID: fixture.workerID), received.capacity)
        XCTAssertEqual(try workerStore.schedulerAdmissions.hostPressure(nodeID: fixture.workerID), received.pressure)

        let shown = try await cli.run(show, as: Show.self).node
        XCTAssertEqual(shown.nodeUUID, fixture.workerID)
        XCTAssertEqual(shown.capacityStatus, "current")
        XCTAssertEqual(shown.capacity, received)
        let listed = try await cli.run(["node", "list", "--json"], as: List.self).nodes
        XCTAssertEqual(listed.count, 2)
        XCTAssertEqual(listed.first { $0.nodeUUID == fixture.workerID }, shown)
        let control = try XCTUnwrap(listed.first { $0.nodeUUID == fixture.authority.controlNodeUUID })
        XCTAssertEqual(control.capacityStatus, "current")
        XCTAssertEqual(control.capacity?.capacity.nodeID, fixture.authority.controlNodeUUID)
        XCTAssertEqual(control.capacity?.pressure.nodeID, fixture.authority.controlNodeUUID)

        let receipt = try XCTUnwrap(shown.capacityReceivedAtMilliseconds)
        let stale = try XCTUnwrap(roster.load(
            nameOrUUID: fixture.workerID.uuidString,
            now: Date(timeIntervalSince1970: Double(receipt) / 1_000 + 31)
        ))
        XCTAssertEqual(stale.capacityStatus, .stale)
        XCTAssertEqual(stale.capacity, received)
    }

    func testRetiredHeartbeatCannotRefreshRosterOrMetricsAfterSameCertificateReconnect() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("hw-heartbeat-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let control = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        let worker = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        try control.migrate()
        try worker.migrate()
        let fixture = try MeasuredWorkerLink(controlStore: control)
        let roster = ClusterNodeRepository(store: control)
        let membership = ClusterWorkerRemovalRepository(store: control)
        let links = DaemonClusterControlLinks()
        let timeout = Duration.seconds(5)
        let identifier = fixture.workerID.uuidString
        let start = ContinuousClock.now

        try await fixture.withLink(from: worker, into: control) { original, _, _ in
            _ = try await DaemonClusterHeartbeats.registerMeasuredLink(
                original, repository: membership, roster: roster, links: links, events: control.events,
                timeout: timeout, sampleAt: start
            )
            let delayed = try await original.session.readMeasuredCompatibleCapacity(timeout: timeout)
            try await fixture.withLink(from: worker, into: control) { replacement, _, _ in
                try links.register(replacement, repository: membership)
                defer { links.discard(replacement) }
                XCTAssertNotEqual(original.id, replacement.id)
                XCTAssertEqual(original.session.worker.certificateSHA256, replacement.session.worker.certificateSHA256)
                let before = try XCTUnwrap(roster.load(nameOrUUID: identifier))
                XCTAssertEqual(delayed.report.capacity.generation, try XCTUnwrap(before.capacity).capacity.generation)
                let events = try control.events.loadAll()

                XCTAssertThrowsError(try DaemonClusterHeartbeats.recordCurrentHeartbeat(
                    delayed, from: original, roster: roster, links: links, events: control.events, sampleAt: start.advanced(by: .seconds(62))
                )) {
                    XCTAssertEqual($0 as? ClusterEnrolledLinkError, .unauthorizedPeer)
                }
                let unchanged = try XCTUnwrap(roster.load(nameOrUUID: identifier))
                XCTAssertEqual(unchanged.condition, before.condition)
                XCTAssertEqual(unchanged.capacity, before.capacity)
                XCTAssertEqual(unchanged.lastHeartbeatAtMilliseconds, before.lastHeartbeatAtMilliseconds)
                XCTAssertEqual(unchanged.capacityReceivedAtMilliseconds, before.capacityReceivedAtMilliseconds)
                XCTAssertEqual(try control.events.loadAll(), events)

                let latest = try await DaemonClusterHeartbeats.receiveHeartbeat(
                    replacement, roster: roster, links: links, events: control.events, timeout: timeout,
                    sampleAt: start.advanced(by: .seconds(63))
                )
                let current = try XCTUnwrap(roster.load(nameOrUUID: identifier))
                XCTAssertEqual(current.capacity, latest)
                XCTAssertEqual(current.condition, "Ready")
                let sample = try XCTUnwrap(control.events.loadAll().last(where: { $0.type == ClusterEventKind.linkHeartbeat.rawValue }))
                XCTAssertEqual(ClusterEventPayload.decode(sample)?.clusterOperationUUID, replacement.session.clusterOperationUUID)
            }
        }
    }

    private struct Show: Decodable, Sendable { let node: Node }
    private struct List: Decodable, Sendable { let nodes: [Node] }

    private struct Node: Decodable, Equatable, Sendable {
        let nodeUUID: UUID
        let capacityStatus: String
        let capacityReceivedAtMilliseconds: Int64?
        let capacity: ClusterNodeCapacityReport?
    }
}

private struct MeasuredWorkerLink: Sendable {
    let workerID: UUID
    let authority: ClusterWorkerRemovalAuthority
    private let control: ClusterNodeAgentTransportSecurityAdapter
    private let worker: ClusterNodeAgentTransportSecurityAdapter

    init(controlStore: SQLiteStateStore) throws {
        let now = Date()
        let generation = try ClusterCertificateGeneration(1)
        var createdCA: RotationLoopbackCA?
        let identity = try ClusterControlIdentityRepository(store: controlStore).initialize(
            productVersion: HostwrightIdentity.version, hasPersistedCredentials: { false }, recover: { _, _ in nil }
        ) { cluster, node in
            let ca = try RotationLoopbackCA(cluster: .init(uuid: cluster), generation: generation, now: now) {
                ClusterCertificateIdentityHandle(identity: $0, certificateChain: $1, credential: $2)
            }
            createdCA = ca
            return try ClusterControlCertificate(clusterUUID: cluster, nodeUUID: node, generation: 1, authorityDER: ca.authority.certificateDER)
        }
        let authority = try XCTUnwrap(ClusterWorkerRemovalRepository(store: controlStore).controlAuthority())
        let ca = try XCTUnwrap(createdCA)
        let clusterID = ClusterID(uuid: identity.clusterUUID)
        let controlID = ClusterNodeID(uuid: identity.controlNodeUUID)
        let workerID = UUID()
        let workerNodeID = ClusterNodeID(uuid: workerID)
        let controlLeaf = try ca.leaf(node: controlID, role: .nodeAgentClient, lifetime: 600, now: now)
        let workerLeaf = try ca.leaf(node: workerNodeID, role: .nodeAgentServer, lifetime: 600, now: now)
        let workerClientLeaf = try ca.leaf(node: workerNodeID, role: .nodeAgentClient, lifetime: 600, now: now)
        let trust = try ClusterCertificateTrustBundle(clusterID: clusterID, activeGeneration: generation, authorities: [ca.authority])
        let timestamp = try ClusterEnrolledLinkHandshake.milliseconds()
        self.control = try ClusterNodeAgentTransportSecurityAdapter(
            side: .client, clusterID: clusterID, localNodeID: controlID, peerNodeID: workerNodeID,
            peerGeneration: generation, localIdentity: controlLeaf.handle, trustBundle: trust, nowMilliseconds: timestamp
        )
        self.worker = try ClusterNodeAgentTransportSecurityAdapter(
            side: .server, clusterID: clusterID, localNodeID: workerNodeID, peerNodeID: controlID,
            peerGeneration: generation, localIdentity: workerLeaf.handle, trustBundle: trust, nowMilliseconds: timestamp
        )
        self.workerID = workerID
        self.authority = authority
        try controlStore.withValidatedConnection { connection in
            try connection.run("""
                INSERT INTO cluster_nodes (node_uuid, name, role, condition, versions_json, address, certificate_generation,
                    leaf_expires_at_ms, server_certificate_sha256, client_certificate_sha256)
                VALUES (?, 'measured-worker', 'worker', 'Unknown', '{}', '127.0.0.1:4431', 1, ?, ?, ?)
                """, bindings: [
                    .text(workerID.uuidString.lowercased()), .int64(Int64(workerLeaf.expiry.timeIntervalSince1970 * 1_000)),
                    .text(workerLeaf.handle.credential.certificateSHA256), .text(workerClientLeaf.handle.credential.certificateSHA256)
                ])
        }
    }

    func withLink<Result>(
        from workerStore: SQLiteStateStore, into controlStore: SQLiteStateStore,
        _ run: (DaemonClusterControlLinks.Link, ClusterQUICLink, Task<Void, Error>) async throws -> Result
    ) async throws -> Result {
        let timeout = Duration.seconds(5)
        let workerID = self.workerID
        let sampler = ClusterControlCapacitySampler(store: workerStore)
        let epoch = ClusterMembershipEpoch(try XCTUnwrap(UInt64(exactly: authority.membershipEpoch)))
        let (listener, port) = try await ClusterQUICListener.listenLoopbackForTests(adapter: worker)
        let result: Result
        do {
            async let accepted = withQUICTimeout(timeout) {
                var arrivals = listener.links.makeAsyncIterator()
                let next = await arrivals.next()
                return try XCTUnwrap(next)
            }
            let link = try await ClusterQUICLink.connect(host: "127.0.0.1", port: port, adapter: control, handshakeTimeout: timeout)
            defer { link.cancel() }
            let servingLink = try await accepted
            defer { servingLink.cancel() }
            guard case .client(let peer) = servingLink.authenticatedPeer else { throw ClusterEnrolledLinkError.unauthorizedPeer }
            let serving = Task {
                try await ClusterEnrolledHeartbeat.serve(
                    on: servingLink, timeout: timeout, authorityForEpoch: { proposed in
                        guard proposed == epoch else { throw ClusterEnrolledLinkError.unauthorizedPeer }
                        return try ClusterSessionAuthority(
                            clusterID: peer.peer.identity.clusterID, nodeID: peer.peer.identity.nodeID,
                            membershipEpoch: proposed, credentials: ClusterSessionCredentialCatalog([peer.sessionCredential]),
                            credentialGenerationAuthorizer: LiveControlLeaf(peer: peer.peer)
                        )
                    }, sample: { try sampler.measure(nodeID: workerID) }, onOrdinaryLinkState: { state, operationUUID in
                        DaemonClusterHeartbeats.recordWorkerLinkState(state, operationUUID: operationUUID, nodeUUID: workerID, events: workerStore.events)
                    }
                )
            }
            defer { serving.cancel() }
            let session = try await ClusterEnrolledHeartbeat.establishControl(
                on: link, controlIdentity: control.localIdentity, membershipEpoch: epoch, timeout: timeout
            )
            let target = try XCTUnwrap(ClusterWorkerEndpointRepository(store: controlStore).activeEndpoints(
                generation: authority.authorityGeneration, after: nil, limit: 1, now: Date()
            ).first)
            let entry = DaemonClusterControlLinks.Link(target: target, authority: authority, session: session, events: controlStore.events)
            result = try await run(entry, link, serving)
        } catch {
            await listener.shutdown()
            throw error
        }
        await listener.shutdown()
        return result
    }

    func ingestMeasurement(from workerStore: SQLiteStateStore, into controlStore: SQLiteStateStore) async throws -> ClusterNodeCapacityReport {
        try await withLink(from: workerStore, into: controlStore) { entry, link, serving in
            let timeout = Duration.seconds(5)
            let session = entry.session
            let links = DaemonClusterControlLinks()
            let roster = ClusterNodeRepository(store: controlStore)
            let repository = ClusterWorkerRemovalRepository(store: controlStore)
            defer { links.discard(entry) }
            let start = ContinuousClock.now
            func receive(at elapsed: Int) async throws -> ClusterNodeCapacityReport {
                try await DaemonClusterHeartbeats.receiveHeartbeat(
                    entry, roster: roster, links: links, events: controlStore.events, timeout: timeout,
                    sampleAt: start.advanced(by: .seconds(elapsed))
                )
            }
            XCTAssertNil(links.link(for: workerID))
            let first = try await DaemonClusterHeartbeats.registerMeasuredLink(
                entry, repository: repository, roster: roster, links: links, events: controlStore.events, timeout: timeout, sampleAt: start
            )
            XCTAssertEqual(links.link(for: workerID)?.id, entry.id)
            XCTAssertEqual(try roster.load(nameOrUUID: workerID.uuidString)?.capacity, first)
            let ongoing = try await session.openStream(priority: .bulk)
            defer { ongoing.cancel() }
            let middle = try await receive(at: 2)
            let latestSample = try await receive(at: 60)
            let liveMetrics = try StateMetricsService(store: controlStore).snapshot().series
            XCTAssertEqual(liveMetrics.first { $0.name == ClusterMetric.openStreams }?.value, 1)
            let traceBytes = 2 * ClusterEnrolledHeartbeat.capacityHeaderBytes
            let expectedBytes = try [first, middle, latestSample].map {
                UInt64(traceBytes + (try ControlPlaneCanonicalJSON.encode($0)).count)
            }
            XCTAssertEqual(liveMetrics.first { $0.name == ClusterMetric.transferredBytes }?.value, expectedBytes.reduce(0, +))
            let report = try await receive(at: 61)
            let remainingBytes = UInt64(traceBytes + (try ControlPlaneCanonicalJSON.encode(report)).count)
            link.cancel()
            await link.waitForShutdown()
            links.discard(entry)
            links.discard(entry)
            let disconnectedMetrics = try StateMetricsService(store: controlStore).snapshot().series
            XCTAssertEqual(disconnectedMetrics.first { $0.name == ClusterMetric.openStreams }?.value, 0)
            XCTAssertEqual(disconnectedMetrics.first { $0.name == ClusterMetric.transferredBytes }?.value,
                           expectedBytes.reduce(remainingBytes, +))
            try await serving.value
            let controlEvents = try controlStore.events.loadAll()
            let workerEvents = try workerStore.events.loadAll()
            let lifecycle = [ClusterEventKind.linkConnected.rawValue, ClusterEventKind.linkDisconnected.rawValue]
            let controlLinkEvents = controlEvents.filter { lifecycle.contains($0.type) }
            let workerLinkEvents = workerEvents.filter { lifecycle.contains($0.type) }
            XCTAssertEqual(controlLinkEvents.map(\.type), lifecycle)
            XCTAssertEqual(workerLinkEvents.map(\.type), lifecycle)

            let heartbeats = controlEvents.filter { $0.type == ClusterEventKind.linkHeartbeat.rawValue }
            XCTAssertEqual(heartbeats.count, 2)
            let payloads = try (heartbeats + controlLinkEvents + workerLinkEvents).map {
                try XCTUnwrap(ClusterEventPayload.decode($0))
            }
            XCTAssertTrue(payloads.allSatisfy { $0.clusterOperationUUID == session.clusterOperationUUID && $0.nodeUUID == workerID })
            let samples = payloads.prefix(heartbeats.count).compactMap(\.link)
            let disconnection = try XCTUnwrap(controlLinkEvents.last.flatMap(ClusterEventPayload.decode))
            XCTAssertEqual(disconnection.link, .init(bytesTransferred: remainingBytes))
            XCTAssertEqual(samples.count, 2)
            XCTAssertTrue(samples.allSatisfy { $0.roundTripMilliseconds != nil })
            XCTAssertNil(samples.first?.heartbeatAgeMilliseconds)
            XCTAssertEqual(samples.last?.heartbeatAgeMilliseconds, 58_000)
            XCTAssertEqual(samples.map(\.openStreams), [0, 1])
            XCTAssertEqual(samples.map(\.bytesTransferred), [expectedBytes[0], expectedBytes[1] + expectedBytes[2]])
            return report
        }
    }

    private struct LiveControlLeaf: ClusterSessionCredentialGenerationAuthorizing {
        let peer: ClusterCertificatePeer

        func permits(_ credential: ClusterSessionCredential, nowMilliseconds: UInt64) throws -> Bool {
            try credential == peer.sessionCredential()
                && peer.notValidBeforeMilliseconds <= nowMilliseconds && nowMilliseconds < peer.notValidAfterMilliseconds
        }
    }
}

private struct MeasuredRosterControlCLI: Sendable {
    private let listener: ControlUnixSocketListener
    private let server: PersistentControlConnectionServer
    private let transport: HostwrightCommandTransportEnvironment

    init(root: URL, store: SQLiteStateStore, roster: ClusterNodeRepository) throws {
        let subject = "measured-roster-owner"
        let now = ISO8601DateFormatter().string(from: Date())
        let identity = try DarwinCurrentControlCodeIdentity.inspect()
        try store.controlIdentities.bootstrap(ControlPeerIdentityRecord(
            subjectID: subject, userID: UInt32(geteuid()), codeIdentity: identity,
            declaredBySubjectID: subject, declaredAt: now, updatedAt: now
        ))
        try store.rbac.bootstrapDefaultRolesAndOwner(subjectID: subject, timestamp: now)
        let adapter = try SQLiteControlIdentitySecurityAdapter(store: store, sessionLifetime: 60)
        let sockets = try ControlUnixSocketListener(path: root.appendingPathComponent("control.sock").path)
        let authenticator = ControlPeerAuthenticator(
            policy: try ControlPeerTrustPolicy(expectedUserID: UInt32(geteuid()), pinnedAdHocCodeDirectoryHashes: [identity.codeDirectoryHash]),
            subjectResolver: adapter, sessionStore: adapter
        )
        var environment = CLIEnvironment.live
        environment.clusterNodeRoster = roster
        let commandEnvironment = environment
        let authorization = RBACAuthorizationEngine(repository: store.rbac)
        self.server = try PersistentControlConnectionServer(
            authenticator: authenticator, requestRepository: ControlRequestRepository(store: store),
            daemonGeneration: 1, socketIdentity: sockets.identity, mutatingOperations: [],
            requestPreparer: { _, request in
                let prepared = try XCTUnwrap(CLIControlCommandExecutor.prepare(request: request, environment: commandEnvironment))
                return try PersistentControlPreparedRequest(request: prepared.request, execution: { _, _ in
                    try CLIControlCommandExecutor.execute(prepared: prepared)
                })
            },
            auditRecorder: TamperEvidentAuditTrail(store: store, keyStore: InMemoryAuditSigningKeyStore()),
            authorizer: { peer, request, time in
                try authorization.authorize(subject: peer.binding.subject, request: request, at: time)
            }
        ) { _, _, _ in
            throw PersistentControlServerError.invalidRequest
        }
        self.listener = sockets
        let client = PersistentControlClient(
            socketPath: sockets.path,
            serverTrustPolicy: PersistentControlServerTrustPolicy(pinnedAdHocCodeDirectoryHashes: [identity.codeDirectoryHash])
        )
        var transport = HostwrightCommandTransportEnvironment.live
        transport.socketPath = { client.socketPath }
        transport.persistentSend = { _, request in try client.send(request) }
        self.transport = transport
    }

    func run<Output: Decodable & Sendable>(_ arguments: [String], as output: Output.Type) async throws -> Output {
        let serving = Task.detached { [listener, server] in
            let descriptor = try listener.accept(timeoutMilliseconds: 10_000)
            defer { _ = Darwin.close(descriptor) }
            try server.serve(descriptor: descriptor)
        }
        let result = await Task.detached { [transport] in
            HostwrightCommandRunner.run(arguments: arguments, environment: transport)
        }.value
        XCTAssertEqual(result.exitCode, 0, result.standardError)
        try await serving.value
        return try JSONDecoder().decode(output, from: Data(result.standardOutput.utf8))
    }
}
