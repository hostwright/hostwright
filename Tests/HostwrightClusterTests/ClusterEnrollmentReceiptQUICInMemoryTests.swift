import Foundation
import HostwrightClusterTestSupport
import HostwrightControlPlane
import HostwrightCore
import HostwrightObservability
import HostwrightScheduler
import XCTest
import X509

@testable import HostwrightCluster
@testable import HostwrightState

final class ClusterEnrollmentReceiptQUICInMemoryTests: XCTestCase {
    func testExpiredLeafCannotReconnectAndRejoinedWorkerKeepsItsAssignment() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hostwright-rejoined-link-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try ReceiptQUICFixture(root: root)
        let worker = try RejoinWorkerLedger(root: root, fixture: fixture)
        try await fixture.requireExpiredLinkRefusal()

        let listener = try await ClusterEnrollmentQUICListener.listen(policy: fixture.policy, invitation: fixture.invitation, receiptOnly: true)
        let receipt: ClusterWorkerEnrollmentReceipt
        do {
            let received = try await fixture.recover(on: listener, substituteClientKey: false)
            receipt = try XCTUnwrap(received)
        } catch {
            await listener.shutdown()
            throw error
        }
        await listener.shutdown()

        let reopened = try worker.install(receipt: receipt, fixture: fixture)
        let journal = ClusterWorkerAssignmentJournal(store: reopened)
        do {
            try await journal.withCurrent(worker.binding, operationUUID: worker.operation, authority: worker.oldAuthority) { _ in
                XCTFail("The old membership epoch authorized the retained assignment.")
            }
            XCTFail("The old membership epoch should be refused.")
        } catch {
            XCTAssertEqual(error as? ClusterAssignmentStateError, .invalidAuthority)
        }
        try await fixture.verifyRejoinedHeartbeat(worker: reopened, binding: worker.binding, operation: worker.operation)
        let rejoinKind = ClusterEventKind.nodeRejoined.rawValue
        let workerEvents = try reopened.events.loadAll()
        XCTAssertEqual(workerEvents.filter { $0.type != rejoinKind }, worker.events)
        let kinds = [ClusterEventKind.nodeJoined.rawValue, rejoinKind]
        let controlEnrollment = try fixture.store.events.loadAll().filter { kinds.contains($0.type) }
        let workerEnrollment = workerEvents.filter { kinds.contains($0.type) }
        XCTAssertEqual(controlEnrollment.map(\.type), kinds)
        XCTAssertEqual(workerEnrollment.map(\.type), kinds)
        let operations = try controlEnrollment.map { try XCTUnwrap(ClusterEventPayload.decode($0)).clusterOperationUUID }
        XCTAssertEqual(try workerEnrollment.map { try XCTUnwrap(ClusterEventPayload.decode($0)).clusterOperationUUID }, operations)
        XCTAssertEqual(Set(operations).count, 2)
        XCTAssertTrue(Set(operations).isDisjoint(with: [fixture.originalInvitation.tokenID, fixture.invitation.tokenID]))
        XCTAssertEqual(try reopened.operationGroups.loadAll(), worker.groups)
    }

    func testExpiredReceiptRequiresBothPreparedKeysOnTheNativeRecoveryLink() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "hostwright-expired-receipt-quic-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try ReceiptQUICFixture(root: root)
        let worker = try RejoinWorkerLedger(root: root, fixture: fixture)
        let listener = try await ClusterEnrollmentQUICListener.listen(
            policy: fixture.policy, invitation: fixture.invitation, receiptOnly: true
        )
        let trail = TamperEvidentAuditTrail(store: fixture.store, keyStore: InMemoryAuditSigningKeyStore())
        let workerTrail = TamperEvidentAuditTrail(store: worker.store, keyStore: InMemoryAuditSigningKeyStore())
        let committedReceipt: ClusterWorkerEnrollmentReceipt
        do {
            do {
                _ = try await fixture.recover(on: listener, substituteClientKey: false, auditRecorder: trail, foreignTrace: true)
                XCTFail("A foreign operation must be refused before enrollment is offered.")
            } catch {
                XCTAssertEqual(error as? ClusterEnrolledLinkError, .invalidHandshake)
            }
            do {
                _ = try await fixture.recover(on: listener, substituteClientKey: true, auditRecorder: trail)
                XCTFail("The receipt was returned without both committed private keys")
            } catch {
                XCTAssertEqual(error as? ClusterEnrollmentError, .invalidProof)
            }
            let recovered = try await fixture.recover(on: listener, substituteClientKey: false, auditRecorder: trail,
                                                      workerAudit: workerTrail) { receipt in
                _ = try worker.install(receipt: receipt, fixture: fixture)
            }
            let receipt = try XCTUnwrap(recovered)
            committedReceipt = receipt
            let legacyReceipt = try await fixture.recover(on: listener, substituteClientKey: false, traceHandshake: false)
            XCTAssertEqual(legacyReceipt, receipt)
            XCTAssertEqual(receipt.membershipEpoch, fixture.epoch)
            XCTAssertEqual(receipt.certificates.nodeAgentServerDER, fixture.server.handle.credential.certificateDER)
            XCTAssertEqual(receipt.certificates.nodeAgentClientDER, fixture.client.handle.credential.certificateDER)
            let state = ClusterEnrollmentRepository(store: fixture.store)
            XCTAssertEqual(try state.recoverPublicReceipt(
                for: fixture.invitation, nowMilliseconds: ClusterEnrollmentToken.milliseconds(Date())
            ).membershipEpoch, fixture.epoch)
        } catch {
            await listener.shutdown()
            throw error
        }
        await listener.shutdown()
        let audit = try trail.exportVerified()
        XCTAssertEqual(try TamperEvidentAuditTrail.verifyExport(audit).health, .healthy)
        let controlRecords = try JSONDecoder().decode(AuditExportBundle.self, from: audit).records.map(\.record)
        let records = controlRecords.filter { $0.reasonCode.hasPrefix("cluster.link.rejoin-recover.") }
        XCTAssertEqual(records.map(\.outcome), ["issued", "unconfirmed", "issued", "acknowledged"])
        let operation = try XCTUnwrap(records.first?.operationRef)
        XCTAssertNotEqual(operation, fixture.invitation.tokenID.uuidString.lowercased())
        XCTAssertEqual(Set(records.compactMap(\.operationRef)), [operation])
        XCTAssertEqual(Set(records.compactMap(\.requestID)).count, 2)
        let offer = ClusterEnrollmentQUICExchange.Offer(invitation: fixture.invitation, requests: fixture.requests)
        let digest = ClusterEnrollmentToken.digest(try ControlPlaneCanonicalJSON.encode(offer))
        for record in records {
            XCTAssertEqual(record.payloadDigest, "sha256:\(digest)")
            XCTAssertEqual(record.subjectID, fixture.invitation.controlNodeUUID.uuidString.lowercased())
            XCTAssertEqual(record.target, "cluster.node.\(fixture.invitation.workerNodeUUID.uuidString.lowercased())")
        }
        let controlReceipts = controlRecords.filter { $0.reasonCode == "cluster.link.enrollment-receipt.acknowledged" }
        XCTAssertEqual(controlReceipts.count, 1)
        let controlReceipt = try XCTUnwrap(controlReceipts.first)
        let workerExport = try workerTrail.exportVerified()
        XCTAssertEqual(try TamperEvidentAuditTrail.verifyExport(workerExport).health, .healthy)
        let workerRecords = try JSONDecoder().decode(AuditExportBundle.self, from: workerExport).records.map(\.record)
        let workerReceipt = try XCTUnwrap(workerRecords.first { $0.reasonCode == "cluster.link.enrollment-receipt.installed" })
        let receiptDigest = ClusterEnrollmentToken.digest(try ControlPlaneCanonicalJSON.encode(committedReceipt))
        XCTAssertEqual(controlReceipt.payloadDigest, "sha256:\(receiptDigest)")
        XCTAssertEqual(workerReceipt.payloadDigest, controlReceipt.payloadDigest)
        XCTAssertEqual(workerReceipt.requestID, controlReceipt.requestID)
        XCTAssertEqual(controlReceipt.requestID, records.last?.requestID)
        XCTAssertNotEqual(controlReceipt.operationRef, operation)
        for store in [fixture.store, worker.store] {
            let event = try XCTUnwrap(store.events.loadAll().last { $0.type == ClusterEventKind.nodeRejoined.rawValue })
            let operation = try XCTUnwrap(ClusterEventPayload.decode(event)).clusterOperationUUID.uuidString.lowercased()
            XCTAssertEqual(controlReceipt.operationRef, operation)
            XCTAssertEqual(workerReceipt.operationRef, operation)
        }
    }
}

private struct ReceiptQUICFixture: Sendable {
    private typealias Wire = ClusterEnrollmentQUICExchange
    private let timeout: Duration = .seconds(5)

    let store: SQLiteStateStore
    let policy: ClusterNodeListenerPolicy
    let invitation: ClusterEnrollmentInvitation
    let originalInvitation: ClusterEnrollmentInvitation
    let originalEpoch: Int64
    let originalServer: RotationLoopbackCA.Leaf
    let originalClient: RotationLoopbackCA.Leaf
    let trust: ClusterCertificateTrustBundle
    let control: RotationLoopbackCA.Leaf
    let server: RotationLoopbackCA.Leaf
    let client: RotationLoopbackCA.Leaf
    let requests: ClusterWorkerCertificateRequests
    let epoch: Int64

    init(root: URL) throws {
        let store = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        try store.migrate()
        let policy = try ClusterWorkerEnrollmentInstallationTests.loopbackPolicy()
        let address = "127.0.0.1:\(policy.port)"
        let now = Date()
        let rejoinDate = now.addingTimeInterval(-1_200)
        let initialDate = rejoinDate.addingTimeInterval(-60)
        let initialTime = try ClusterEnrollmentToken.milliseconds(initialDate)
        let rejoinTime = try ClusterEnrollmentToken.milliseconds(rejoinDate)
        let generation = try ClusterCertificateGeneration(1)
        var createdCA: RotationLoopbackCA?
        let identity = try ClusterControlIdentityRepository(store: store).initialize(
            productVersion: "0.0.3", hasPersistedCredentials: { false }, recover: { _, _ in nil }
        ) { cluster, control in
            let ca = try RotationLoopbackCA(cluster: ClusterID(uuid: cluster), generation: generation, now: initialDate) {
                ClusterCertificateIdentityHandle(identity: $0, certificateChain: $1, credential: $2)
            }
            createdCA = ca
            return try ClusterControlCertificate(
                clusterUUID: cluster, nodeUUID: control, generation: 1, authorityDER: ca.authority.certificateDER
            )
        }
        let ca = try XCTUnwrap(createdCA)
        let repo = ClusterEnrollmentRepository(store: store)
        let firstDigest = ClusterEnrollmentToken.digest(Data(repeating: 1, count: 32))
        let first = try repo.reserve(
            tokenID: UUID(), secretSHA256: firstDigest, nodeName: "receipt-worker", nodeAddress: address,
            nowMilliseconds: initialTime, verifyAuthority: { _ in }, saveSecret: {}
        )
        let worker = ClusterNodeID(uuid: first.workerNodeUUID)
        let oldServer = try ca.leaf(node: worker, role: .nodeAgentServer, lifetime: 30, now: initialDate)
        let oldClient = try ca.leaf(node: worker, role: .nodeAgentClient, lifetime: 30, now: initialDate)
        let original = try repo.enroll(first, secretSHA256: firstDigest, nowMilliseconds: { initialTime }) {
            try Self.certificates(ca: ca, server: oldServer, client: oldClient)
        }

        let rejoinDigest = ClusterEnrollmentToken.digest(Data(repeating: 2, count: 32))
        let invitation = try repo.reserve(
            tokenID: UUID(), secretSHA256: rejoinDigest, nodeName: "receipt-worker", nodeAddress: nil,
            nowMilliseconds: rejoinTime, rejoin: true, verifyAuthority: { _ in }, saveSecret: {}
        )
        let server = try ca.leaf(node: worker, role: .nodeAgentServer, lifetime: 3_600, now: rejoinDate)
        let client = try ca.leaf(node: worker, role: .nodeAgentClient, lifetime: 3_600, now: rejoinDate)
        let committed = try repo.enroll(
            invitation, secretSHA256: rejoinDigest, nowMilliseconds: { rejoinTime }, consumeRejoinSecret: {}
        ) { try Self.certificates(ca: ca, server: server, client: client) }
        self.store = store
        self.invitation = invitation
        self.policy = policy
        originalInvitation = first
        originalEpoch = original.membershipEpoch
        originalServer = oldServer
        originalClient = oldClient
        trust = try ClusterCertificateTrustBundle(clusterID: ca.cluster, activeGeneration: generation, authorities: [ca.authority])
        self.server = server
        self.client = client
        self.epoch = committed.membershipEpoch
        self.control = try ca.leaf(node: ClusterNodeID(uuid: identity.controlNodeUUID), role: .nodeAgentClient, lifetime: 600, now: now)
        self.requests = try ClusterWorkerCertificateRequests(
            nodeAgentServerDER: ClusterWorkerCertificateRequests.makeRequest(
                privateKey: server.key, clusterID: ca.cluster, nodeID: worker, role: .nodeAgentServer
            ),
            nodeAgentClientDER: ClusterWorkerCertificateRequests.makeRequest(
                privateKey: client.key, clusterID: ca.cluster, nodeID: worker, role: .nodeAgentClient
            )
        )
    }

    func recover(
        on listener: ClusterEnrollmentQUICListener, substituteClientKey: Bool,
        auditRecorder: (any ControlSecurityAuditRecording)? = nil, workerAudit: (any ControlSecurityAuditRecording)? = nil,
        foreignTrace: Bool = false, traceHandshake: Bool = true, installReceipt: (@Sendable (ClusterWorkerEnrollmentReceipt) throws -> Void)? = nil
    ) async throws -> ClusterWorkerEnrollmentReceipt? {
        let authority = ClusterEnrollmentAuthority(store: SQLiteStateStore(configuration: store.configuration))
        XCTAssertTrue(try authority.receiptOnlyDial(invitation))
        let controlLink = try await ClusterEnrollmentQUICLink.connect(
            invitation: invitation, controlIdentity: control.handle, handshakeTimeout: timeout, receiptOnly: true,
            traceHandshake: traceHandshake
        )
        defer { controlLink.cancel() }
        async let serving: Void = withQUICTimeout(timeout) {
            try await Wire.exchangeAsControl(over: controlLink, authority: authority, auditRecorder: auditRecorder)
        }
        let result = try await withQUICTimeout(timeout) {
            var links = listener.links.makeAsyncIterator()
            let accepted = await links.next()
            let workerLink = try XCTUnwrap(accepted)
            defer { workerLink.cancel() }
            let stream = try await workerLink.openWorkerStream()
            defer { stream.cancel() }
            let operation = try workerLink.wireOperation()
            XCTAssertEqual(workerLink.tracesHandshake, traceHandshake)
            XCTAssertEqual(controlLink.tracesHandshake, traceHandshake)
            XCTAssertEqual(operation, try controlLink.wireOperation())
            let offer = Wire.Offer(invitation: invitation, requests: requests)
            try await offer.send(to: stream, operation: foreignTrace ? UUID() : operation)
            if foreignTrace {
                let response = try? await stream.receiveFrame(maximumPayloadBytes: Wire.Challenge.maximumBytes)
                XCTAssertNil(response)
                return nil as ClusterWorkerEnrollmentReceipt?
            }
            let challenge = try await Wire.Challenge.receive(from: stream, operation: operation)
            try challenge.requireInvitation(invitation)
            XCTAssertEqual(challenge.mode, .recover)
            XCTAssertNil(challenge.controlProof)
            let context = try requests.proofContext(channelBinding: workerLink.channelBinding, challenge: challenge.nonce)
            let message = try ClusterEnrollmentRecoveryProof.input(invitation: invitation, context: context)
            let clientKey = substituteClientKey ? control.key : client.key
            let proof = try ClusterEnrollmentRecoveryProof(
                serverSignature: Data(server.key.sign(bytes: message, signatureAlgorithm: .ecdsaWithSHA256).rawRepresentation),
                clientSignature: Data(clientKey.sign(bytes: message, signatureAlgorithm: .ecdsaWithSHA256).rawRepresentation)
            )
            try await Wire.Proof(tokenID: invitation.tokenID, mode: .recover, tokenMAC: nil, keyProof: proof).send(to: stream, operation: operation)
            if substituteClientKey {
                let response = try? await stream.receiveFrame(maximumPayloadBytes: Wire.Receipt.maximumBytes)
                XCTAssertNil(response)
                return nil as ClusterWorkerEnrollmentReceipt?
            }
            let receipt = try await Wire.Receipt.receive(from: stream, operation: operation)
            XCTAssertEqual(receipt.tokenID, invitation.tokenID)
            if let installReceipt, let workerAudit {
                try installReceipt(receipt.value)
                let signedAudit = ClusterExecutionWireAudit(recorder: workerAudit,
                    subject: invitation.controlNodeUUID.uuidString.lowercased(), side: .worker)
                let attempt = try Wire.enrollmentAuditRequest(invitation: invitation, offer: offer, challenge: challenge)
                try Wire.recordMembershipReceipt(receipt.value, invitation: invitation, attempt: attempt, audit: signedAudit)
            }
            try await ClusterHandshakeFrame.send(Data([1]), operation: operation, to: stream, limit: 1)
            try await stream.finishSending()
            let trailing = try await stream.receiveFrame(maximumPayloadBytes: 1)
            XCTAssertNil(trailing)
            return receipt.value
        }
        try await serving
        return result
    }

    func requireExpiredLinkRefusal() async throws {
        let now = try ClusterEnrolledLinkHandshake.milliseconds()
        let controlAdapter = try enrolledAdapter(.client, leaf: control, now: now)
        XCTAssertThrowsError(try controlAdapter.authenticateServer(
            certificateDER: originalServer.handle.credential.certificateDER, nowMilliseconds: now
        )) {
            XCTAssertEqual($0 as? ClusterNodeAgentTransportSecurityError, .peerCertificateRejected(.certificateExpired))
        }
        let previous = try enrolledAdapter(.server, leaf: originalServer, now: UInt64(originalInvitation.issuedAtMilliseconds))
        let (listener, port) = try await ClusterQUICListener.listenLoopbackForTests(adapter: previous)
        do {
            let expired = try await ClusterQUICLink.connect(
                host: "127.0.0.1", port: port, adapter: controlAdapter, handshakeTimeout: .seconds(1)
            )
            expired.cancel()
            XCTFail("The expired worker leaf opened an enrolled link.")
        } catch is CancellationError {
            await listener.shutdown()
            throw CancellationError()
        } catch {}
        await listener.shutdown()
    }

    func verifyRejoinedHeartbeat(worker: SQLiteStateStore, binding: ClusterAssignmentBinding, operation: UUID) async throws {
        let now = try ClusterEnrolledLinkHandshake.milliseconds()
        let controlAdapter = try enrolledAdapter(.client, leaf: control, now: now)
        let workerAdapter = try enrolledAdapter(.server, leaf: server, now: now)
        let membership = ClusterWorkerMembershipRepository(store: worker)
        let credential = try membership.workerCredential()
        let epoch = ClusterMembershipEpoch(UInt64(credential.membershipEpoch))
        let report = try capacityReport(node: credential.nodeUUID)
        let authority = try ClusterWorkerAssignmentAuthority(
            clusterUUID: credential.clusterUUID, nodeUUID: credential.nodeUUID, controlNodeUUID: credential.controlNodeUUID,
            caSHA256: credential.authoritySHA256, certificateGeneration: credential.generation, membershipEpoch: credential.membershipEpoch,
            controlRelease: HostwrightIdentity.version, expiresAt: Date(timeIntervalSince1970: Double(credential.expiresAtMilliseconds) / 1_000)
        )
        let timeout = self.timeout
        let (listener, port) = try await ClusterQUICListener.listenLoopbackForTests(adapter: workerAdapter)
        do {
            async let accepted = withQUICTimeout(timeout) {
                var links = listener.links.makeAsyncIterator()
                let next = await links.next()
                return try XCTUnwrap(next)
            }
            let link = try await ClusterQUICLink.connect(host: "127.0.0.1", port: port, adapter: controlAdapter, handshakeTimeout: timeout)
            defer { link.cancel() }
            let workerLink = try await accepted
            defer { workerLink.cancel() }
            guard case .client(let peer) = workerLink.authenticatedPeer,
                  case .server(let workerPeer) = link.authenticatedPeer else { throw ClusterEnrolledLinkError.unauthorizedPeer }
            XCTAssertEqual(workerPeer.identity.nodeID, ClusterNodeID(uuid: originalInvitation.workerNodeUUID))
            XCTAssertEqual(workerPeer.certificateSHA256, credential.serverSHA256)
            let roster = ClusterWorkerRemovalRepository(store: store)
            let current = try XCTUnwrap(roster.controlAuthority())
            XCTAssertEqual(current.membershipEpoch, credential.membershipEpoch)
            try roster.requireActiveWorker(credential.nodeUUID, authority: current, presentedLeaf: .server(workerPeer.certificateSHA256))
            XCTAssertThrowsError(try roster.requireActiveWorker(
                credential.nodeUUID, authority: current, presentedLeaf: .server(originalServer.handle.credential.certificateSHA256)
            ))
            let serving = Task {
                try await ClusterEnrolledHeartbeat.serve(
                    on: workerLink, timeout: timeout, authorityForEpoch: { proposed in
                        guard proposed == epoch, try membership.workerCredential() == credential else {
                            throw ClusterEnrolledLinkError.unauthorizedPeer
                        }
                        return try ClusterSessionAuthority(
                            clusterID: peer.peer.identity.clusterID, nodeID: peer.peer.identity.nodeID, membershipEpoch: proposed,
                            credentials: ClusterSessionCredentialCatalog([peer.sessionCredential]),
                            credentialGenerationAuthorizer: RejoinLoopbackControlCredential(peer: peer.peer)
                        )
                    }, sample: {
                        try await ClusterWorkerAssignmentJournal(store: worker).withCurrent(
                            binding, operationUUID: operation, authority: authority
                        ) { retained in
                            XCTAssertEqual(retained.binding, binding)
                            XCTAssertEqual(retained.clusterOperationUUID, operation)
                            return report
                        }
                    }
                )
            }
            defer { serving.cancel() }
            let session = try await ClusterEnrolledHeartbeat.establishControl(
                on: link, controlIdentity: controlAdapter.localIdentity, membershipEpoch: epoch, timeout: timeout
            )
            defer { session.cancel() }
            let heartbeat = try await session.readCapacity(timeout: timeout)
            XCTAssertEqual(heartbeat.capacity.nodeID, credential.nodeUUID)
        } catch {
            await listener.shutdown()
            throw error
        }
        await listener.shutdown()
    }

    private func enrolledAdapter(
        _ side: ClusterNodeAgentTransportSecuritySide, leaf: RotationLoopbackCA.Leaf, now: UInt64
    ) throws -> ClusterNodeAgentTransportSecurityAdapter {
        let local = side == .client ? invitation.controlNodeUUID : invitation.workerNodeUUID
        let peer = side == .client ? invitation.workerNodeUUID : invitation.controlNodeUUID
        return try ClusterNodeAgentTransportSecurityAdapter(
            side: side, clusterID: trust.clusterID, localNodeID: ClusterNodeID(uuid: local), peerNodeID: ClusterNodeID(uuid: peer),
            peerGeneration: trust.activeGeneration, localIdentity: leaf.handle, trustBundle: trust, nowMilliseconds: now
        )
    }

    private func capacityReport(node: UUID) throws -> ClusterNodeCapacityReport {
        let observed = ISO8601DateFormatter().string(from: Date())
        return try ClusterNodeCapacityReport(
            capacity: SchedulerNodeCapacitySnapshot(
                nodeID: node, capacity: ResourceVector(["cpu": 4, "memory": 4_294_967_296]), generation: 1, observedAt: observed
            ),
            pressure: SchedulerHostPressureRecord(
                nodeID: node, posture: SchedulerHostPosture(), generation: 1, observedAt: observed,
                evidenceDigest: String(repeating: "d", count: 64),
                policyState: SchedulerHostPressurePolicyState(
                    version: SchedulerHostPressurePolicyState.currentVersion, reasonCodes: [.allowed],
                    nextHysteresisState: .init(
                        posture: .allowed, consecutiveClearObservations: 0, version: SchedulerHostPressurePolicyState.currentVersion
                    )
                )
            )
        )
    }

    private static func certificates(ca: RotationLoopbackCA, server: RotationLoopbackCA.Leaf, client: RotationLoopbackCA.Leaf)
        throws -> ClusterEnrollmentRepository.SignedWorker {
        try ClusterEnrollmentRepository.SignedWorker(
            authorityDER: ca.authority.certificateDER, serverDER: server.handle.credential.certificateDER,
            clientDER: client.handle.credential.certificateDER,
            leafExpiresAtMilliseconds: ClusterEnrollmentToken.milliseconds(min(server.expiry, client.expiry))
        )
    }
}

private struct RejoinLoopbackControlCredential: ClusterSessionCredentialGenerationAuthorizing {
    let peer: ClusterCertificatePeer

    func permits(_ credential: ClusterSessionCredential, nowMilliseconds: UInt64) throws -> Bool {
        try credential == peer.sessionCredential()
            && peer.notValidBeforeMilliseconds <= nowMilliseconds && nowMilliseconds < peer.notValidAfterMilliseconds
    }
}

private struct RejoinWorkerLedger: Sendable {
    let store: SQLiteStateStore
    let binding: ClusterAssignmentBinding
    let operation: UUID
    let events: [EventRecord]
    let groups: [OperationGroupRecord]
    let oldAuthority: ClusterWorkerAssignmentAuthority

    init(root: URL, fixture: ReceiptQUICFixture) throws {
        let store = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        try store.migrate()
        let membership = ClusterWorkerMembershipRepository(store: store)
        let original = fixture.originalInvitation
        let oldServer = fixture.originalServer.handle.credential
        let oldClient = fixture.originalClient.handle.credential
        let caDER = try XCTUnwrap(fixture.trust.authorities.first?.certificateDER)
        try membership.prepare(original, nowMilliseconds: original.issuedAtMilliseconds) { XCTAssertTrue($0) }
        try membership.install(
            original, membershipEpoch: fixture.originalEpoch, serverSHA256: oldServer.certificateSHA256,
            clientSHA256: oldClient.certificateSHA256, expiresAtMilliseconds: ClusterEnrollmentToken.milliseconds(
                min(fixture.originalServer.expiry, fixture.originalClient.expiry)
            ), authorityDER: caDER, nowMilliseconds: original.issuedAtMilliseconds, activateCredentials: {}
        )
        let credential = try membership.workerCredential()
        let project = UUID()
        let inputs = try ClusterAssignmentRecoveryInputs(
            canonicalManifest: "version: 3\nproject: demo\n",
            canonicalPlacementMapJSON: """
                {"projectUUID":"\(project.uuidString)","replicas":[{"epoch":1,"nodeUUID":"\(original.workerNodeUUID.uuidString)","replicaIndex":0,"serviceName":"api"}]}
                """
        )
        let binding = try ClusterAssignmentBinding(
            assignmentUUID: UUID(), projectUUID: project, generation: 5, fencingToken: UUID(),
            manifestSHA256: inputs.manifestSHA256, placementMapSHA256: inputs.placementMapSHA256,
            nodePlanSHA256: String(repeating: "a", count: 64)
        )
        // Seed the assignment and operation history from before expiry without waiting for the fixture's past leaf to expire.
        let oldAuthority = try ClusterWorkerAssignmentAuthority(
            clusterUUID: credential.clusterUUID, nodeUUID: credential.nodeUUID, controlNodeUUID: credential.controlNodeUUID,
            caSHA256: credential.authoritySHA256, certificateGeneration: credential.generation, membershipEpoch: credential.membershipEpoch,
            controlRelease: HostwrightIdentity.version, expiresAt: Date().addingTimeInterval(120)
        )
        let operation = UUID()
        _ = try ClusterWorkerAssignmentJournal(store: store).accept(binding, inputs: inputs, operationUUID: operation, authority: oldAuthority)
        let group = UUID()
        let stamp = ISO8601DateFormatter().string(from: Date())
        let groupID = group.uuidString.lowercased()
        _ = try store.operationGroups.acquire(OperationGroupRecord(
            id: groupID, operationID: operation.uuidString.lowercased(), groupKind: "lifecycle-v1", projectID: "project-demo",
            serviceName: nil, plannedActionType: "up", status: .active, groupIdempotencyKey: binding.nodePlanSHA256,
            planHash: binding.nodePlanSHA256, checkpoint: "intent-persisted", lockOwner: "rejoin-fixture", lockExpiresAt: nil,
            rollbackAvailable: false, manualRecoveryHintRedacted: "", createdAt: stamp, updatedAt: stamp, metadataJSONRedacted: "{}",
            fencingToken: binding.fencingToken.uuidString.lowercased()
        ))
        try store.operationGroups.finish(groupID: groupID, status: .succeeded, checkpoint: "verified",
                                         manualRecoveryHintRedacted: "", updatedAt: stamp, metadataJSONRedacted: "{}")
        try membership.prepare(fixture.invitation, nowMilliseconds: fixture.invitation.issuedAtMilliseconds) { XCTAssertTrue($0) }
        self.store = store
        self.binding = binding
        self.operation = operation
        self.events = try store.events.loadAll()
        self.groups = try store.operationGroups.loadAll()
        self.oldAuthority = oldAuthority
    }

    func install(receipt: ClusterWorkerEnrollmentReceipt, fixture: ReceiptQUICFixture) throws -> SQLiteStateStore {
        let now = Date()
        let timestamp = try ClusterEnrollmentToken.milliseconds(now)
        let invitation = fixture.invitation
        let token = try ClusterEnrollmentToken(invitation: invitation, secret: Data(repeating: 2, count: 32))
        try receipt.certificates.verify(for: token, matching: fixture.requests, now: now)
        let reopened = SQLiteStateStore(configuration: store.configuration)
        let membership = ClusterWorkerMembershipRepository(store: reopened)
        XCTAssertEqual(invitation.workerNodeUUID, fixture.originalInvitation.workerNodeUUID)
        XCTAssertEqual(receipt.membershipEpoch, fixture.originalEpoch + 1)
        try membership.prepare(invitation, nowMilliseconds: timestamp, receiptOnly: true) { XCTAssertFalse($0) }
        var retired: [UUID] = []
        try membership.install(
            invitation, membershipEpoch: receipt.membershipEpoch,
            serverSHA256: ClusterEnrollmentToken.digest(receipt.certificates.nodeAgentServerDER),
            clientSHA256: ClusterEnrollmentToken.digest(receipt.certificates.nodeAgentClientDER),
            expiresAtMilliseconds: receipt.certificates.leafExpiresAtMilliseconds(), authorityDER: receipt.certificates.authorityDER,
            nowMilliseconds: timestamp, receiptOnly: true, retireCredentialOwner: { retired.append($0) }, activateCredentials: {}
        )
        XCTAssertEqual(retired, [fixture.originalInvitation.tokenID])
        return reopened
    }
}
