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
@testable import HostwrightDaemon
import HostwrightPolicy
@testable import HostwrightState

final class DaemonClusterMeasuredRosterTests: XCTestCase {
    func testRestoredControlStoresAnAheadWorkersInventoryWithoutLiftingTheHold() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hostwright-restore-inventory-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let control = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        let worker = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        try control.migrate()
        try worker.migrate()
        let fixture = try MeasuredWorkerLink(controlStore: control)
        try await fixture.collectRestoreInventory(controlStore: control, workerStore: worker)
    }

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
        let received = try await fixture.ingestMeasurement(from: workerStore, into: roster)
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
    private let controlLeaf: ClusterCertificateIdentityHandle
    private let trust: ClusterCertificateTrustBundle
    private let workerClientSHA256: String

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
        self.trust = trust
        self.controlLeaf = controlLeaf.handle
        self.workerClientSHA256 = workerClientLeaf.handle.credential.certificateSHA256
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

    func collectRestoreInventory(controlStore: SQLiteStateStore, workerStore: SQLiteStateStore) async throws {
        let (listener, port) = try await ClusterQUICListener.listenLoopbackForTests(adapter: worker)
        defer { listener.cancel() }
        let address = "127.0.0.1:\(port)"
        try controlStore.withValidatedConnection {
            try $0.run("UPDATE cluster_nodes SET address = ? WHERE node_uuid = ?",
                       bindings: [.text(address), .text(workerID.uuidString.lowercased())])
        }
        let maintenance = try StateMaintenanceService(store: controlStore)
        let backup = try maintenance.createBackup()

        let now = Date()
        let stamp = try ClusterEnrollmentToken.milliseconds(now)
        let invitation = ClusterEnrollmentInvitation(
            tokenID: UUID(), clusterUUID: authority.clusterUUID, controlNodeUUID: authority.controlNodeUUID,
            workerNodeUUID: workerID, nodeName: "measured-worker", nodeAddress: address,
            authoritySHA256: authority.authoritySHA256, authorityGeneration: authority.authorityGeneration,
            issuedAtMilliseconds: stamp, expiresAtMilliseconds: stamp + ClusterEnrollmentInvitation.lifetimeMilliseconds
        )
        let membership = ClusterWorkerMembershipRepository(store: workerStore)
        try membership.prepare(invitation) { XCTAssertTrue($0) }
        try membership.install(
            invitation, membershipEpoch: authority.membershipEpoch + 1, serverSHA256: worker.localIdentity.certificateSHA256,
            clientSHA256: workerClientSHA256, expiresAtMilliseconds: stamp + 60_000,
            authorityDER: XCTUnwrap(trust.authorities.first).certificateDER, activateCredentials: {}
        )
        let credential = try membership.workerCredential()
        let assignmentAuthority = try ClusterWorkerAssignmentAuthority(
            clusterUUID: credential.clusterUUID, nodeUUID: credential.nodeUUID, controlNodeUUID: credential.controlNodeUUID,
            caSHA256: credential.authoritySHA256, certificateGeneration: credential.generation,
            membershipEpoch: credential.membershipEpoch, controlRelease: HostwrightIdentity.version,
            expiresAt: now.addingTimeInterval(60)
        )
        let project = UUID()
        let inputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: "version: 3\nproject: demo\n",
                                                        canonicalPlacementMapJSON: "{\"projectUUID\":\"\(project.uuidString)\",\"replicas\":[]}")
        let binding = try ClusterAssignmentBinding(
            assignmentUUID: UUID(), projectUUID: project, generation: 2, fencingToken: UUID(),
            manifestSHA256: inputs.manifestSHA256, placementMapSHA256: inputs.placementMapSHA256,
            nodePlanSHA256: String(repeating: "a", count: 64)
        )
        _ = try ClusterWorkerAssignmentJournal(store: workerStore).accept(
            binding, inputs: inputs, operationUUID: UUID(), authority: assignmentAuthority
        )
        let plan = try maintenance.restorePlan(backupID: backup.backupID)
        _ = try maintenance.restore(backupID: backup.backupID, confirmationToken: plan.confirmationToken)
        let restored = SQLiteStateStore(configuration: controlStore.configuration)
        let repository = ClusterRestoreInventoryRepository(store: restored)
        let request = try XCTUnwrap(repository.pendingRequests().first)
        let workerInventory = DaemonClusterRestoreInventory(store: workerStore)
        let workerTask = Task {
            try await withQUICTimeout(.seconds(8)) {
                var arrivals = listener.links.makeAsyncIterator()
                let next = await arrivals.next()
                let link = try XCTUnwrap(next)
                defer { link.cancel() }
                guard case .client(let peer) = link.authenticatedPeer else { throw ClusterEnrolledLinkError.unauthorizedPeer }
                try await ClusterEnrolledHeartbeat.serve(
                    on: link, timeout: .seconds(5), authorityForEpoch: { _ in
                        XCTFail("Restore inventory must use its dedicated authentication route.")
                        throw ClusterEnrolledLinkError.unauthorizedPeer
                    }, sample: {
                        XCTFail("Restore inventory must not sample capacity.")
                        throw ClusterEnrolledLinkError.unauthorizedPeer
                    }, restoreInventoryAuthority: { epoch in
                        XCTAssertEqual(epoch.value, UInt64(authority.membershipEpoch))
                        return try ClusterSessionAuthority(
                            clusterID: peer.peer.identity.clusterID, nodeID: peer.peer.identity.nodeID, membershipEpoch: epoch,
                            credentials: ClusterSessionCredentialCatalog([peer.sessionCredential]),
                            credentialGenerationAuthorizer: LiveControlLeaf(peer: peer.peer)
                        )
                    }, restoreInventory: { bytes, session in
                        try await workerInventory.reply(to: bytes, on: session, credential: credential)
                    }
                )
            }
        }
        defer { workerTask.cancel() }
        _ = try await DaemonClusterRestoreInventory(store: restored).sweep(after: nil) { _ in (controlLeaf, trust) }
        _ = try await workerTask.value
        XCTAssertTrue(try repository.pendingRequests().isEmpty)
        XCTAssertNil(try ClusterWorkerRemovalRepository(store: restored).controlAuthority())
        try restored.withValidatedConnection(readOnly: true) { connection in
            XCTAssertEqual(try connection.query("""
                SELECT node_uuid, recovery_uuid, node_membership_epoch, next_project_uuid
                FROM cluster_recovery_worker_receipts
                """), [[workerID.uuidString.lowercased(), request.recoveryUUID.uuidString.lowercased(),
                         String(credential.membershipEpoch), nil]])
            XCTAssertEqual(try connection.query("SELECT project_uuid, generation, fencing_token FROM cluster_recovery_generation_floors"),
                           [[project.uuidString.lowercased(), "2", binding.fencingToken.uuidString.lowercased()]])
        }
    }

    func ingestMeasurement(from workerStore: SQLiteStateStore, into roster: ClusterNodeRepository) async throws -> ClusterNodeCapacityReport {
        let timeout = Duration.seconds(5)
        let workerID = self.workerID
        let sampler = ClusterControlCapacitySampler(store: workerStore)
        let epoch = ClusterMembershipEpoch(try XCTUnwrap(UInt64(exactly: authority.membershipEpoch)))
        let (listener, port) = try await ClusterQUICListener.listenLoopbackForTests(adapter: worker)
        let report: ClusterNodeCapacityReport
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
                    }, sample: { try sampler.measure(nodeID: workerID) }
                )
            }
            defer { serving.cancel() }
            let session = try await ClusterEnrolledHeartbeat.establishControl(
                on: link, controlIdentity: control.localIdentity, membershipEpoch: epoch, timeout: timeout
            )
            report = try await session.readCapacity(timeout: timeout)
            try roster.recordWorkerReport(report, authenticatedWorker: .init(
                clusterUUID: authority.clusterUUID, nodeUUID: workerID, certificateGeneration: authority.authorityGeneration,
                authoritySHA256: session.worker.authorityCertificateSHA256, presentedLeaf: .server(session.worker.certificateSHA256)
            ), authority: authority)
        } catch {
            await listener.shutdown()
            throw error
        }
        await listener.shutdown()
        return report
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
