import Darwin
import Foundation
import HostwrightRuntime
import HostwrightCore
import Security
import XCTest

@testable import HostwrightCluster
@testable import HostwrightState

final class ClusterWorkerEnrollmentInstallationTests: XCTestCase {
    func testNativeWorkerInstallationRecoversAfterMembershipCommitFailure() throws {
        try withWorkerInstallationFixture { fixture in
            let original = fixture.worker()
            let enrollment = try fixture.enroll(original)
            try fixture.workerStore.withValidatedConnection { connection in
                try connection.run("""
                    CREATE TRIGGER abort_worker_membership BEFORE INSERT ON cluster_membership
                    BEGIN SELECT RAISE(ABORT, 'worker membership interrupted'); END
                    """)
            }
            XCTAssertThrowsError(try original.install(
                enrollment.receipt, for: enrollment.token, matching: enrollment.requests,
                authenticatedControl: enrollment.control, now: fixture.issuedAt
            )) { XCTAssertTrue(String(describing: $0).contains("worker membership interrupted")) }
            XCTAssertThrowsError(try original.activeIdentity(role: .nodeAgentServer, now: fixture.issuedAt)) {
                XCTAssertEqual($0 as? ClusterWorkerCredentialError, .unavailable)
            }
            try fixture.workerStore.withValidatedConnection { connection in
                XCTAssertEqual(try connection.query("SELECT owner_uuid FROM cluster_worker_credential_owners"), [[
                    enrollment.token.invitation.tokenID.uuidString.lowercased()
                ]])
                XCTAssertTrue(try connection.query("SELECT 1 FROM cluster_membership").isEmpty)
                try connection.run("DROP TRIGGER abort_worker_membership")
            }

            let reopened = ClusterWorkerEnrollmentInstallation(
                store: SQLiteStateStore(configuration: fixture.workerStore.configuration), keychain: fixture.workerKeychain
            )
            let recoveredRequests = try reopened.prepare(for: enrollment.token, now: fixture.issuedAt)
            XCTAssertEqual(try recoveredRequests.validatedPublicKeys(for: enrollment.token.invitation).server,
                           try enrollment.requests.validatedPublicKeys(for: enrollment.token.invitation).server)
            try reopened.install(
                enrollment.receipt, for: enrollment.token, matching: recoveredRequests,
                authenticatedControl: enrollment.control, now: fixture.issuedAt
            )
            let recoveredIdentity = try reopened.activeIdentity(role: .nodeAgentServer, now: fixture.issuedAt)
            try reopened.install(
                enrollment.receipt, for: enrollment.token, matching: recoveredRequests,
                authenticatedControl: enrollment.control, now: fixture.issuedAt
            )
            XCTAssertEqual(try reopened.activeIdentity(role: .nodeAgentServer, now: fixture.issuedAt).credential,
                           recoveredIdentity.credential)
            try fixture.assertInstalled(enrollment, worker: reopened)

            let wrongKeychain = ClusterWorkerEnrollmentInstallation(store: fixture.workerStore, keychain: fixture.controlKeychain)
            XCTAssertThrowsError(try wrongKeychain.activeIdentity(role: .nodeAgentServer, now: fixture.issuedAt))
            XCTAssertThrowsError(try wrongKeychain.prepare(for: enrollment.token, now: fixture.issuedAt)) {
                XCTAssertEqual($0 as? ClusterCertificateLifecycleError, .tampered)
            }
            XCTAssertEqual(try reopened.activeIdentity(role: .nodeAgentServer, now: fixture.issuedAt).credential,
                           recoveredIdentity.credential)
        }
    }

    func testWorkerInstallRejectsWrongControlAndConflictingReplayWithoutChangingMembership() throws {
        try withWorkerInstallationFixture { fixture in
            let worker = fixture.worker()
            let enrollment = try fixture.enroll(worker)
            let certificates = enrollment.receipt.certificates
            let wrongControl = try enrollment.token.pinnedVerifier(authorityDER: certificates.authorityDER).verify(
                peerCertificateDER: certificates.nodeAgentClientDER,
                expectedIdentity: enrollment.token.certificateIdentity(node: enrollment.token.invitation.workerNodeUUID, role: .nodeAgentClient),
                nowMilliseconds: UInt64(ClusterEnrollmentToken.milliseconds(fixture.issuedAt))
            )
            XCTAssertThrowsError(try worker.install(
                enrollment.receipt, for: enrollment.token, matching: enrollment.requests,
                authenticatedControl: wrongControl, now: fixture.issuedAt
            )) { XCTAssertEqual($0 as? ClusterWorkerCredentialError, .invalidAuthority) }
            XCTAssertThrowsError(try worker.activeIdentity(role: .nodeAgentServer, now: fixture.issuedAt))

            let controlStore = ClusterWorkerEnrollmentInstallation(store: fixture.controlStore, keychain: fixture.controlKeychain)
            XCTAssertThrowsError(try controlStore.prepare(for: enrollment.token, now: fixture.issuedAt)) {
                XCTAssertEqual($0 as? ClusterWorkerCredentialError, .invalidAuthority)
            }
            try worker.install(
                enrollment.receipt, for: enrollment.token, matching: enrollment.requests,
                authenticatedControl: enrollment.control, now: fixture.issuedAt
            )
            let changedEpoch = try ClusterWorkerEnrollmentReceipt(
                certificates: certificates, membershipEpoch: enrollment.receipt.membershipEpoch + 1
            )
            XCTAssertThrowsError(try worker.install(
                changedEpoch, for: enrollment.token, matching: enrollment.requests,
                authenticatedControl: enrollment.control, now: fixture.issuedAt
            )) { XCTAssertEqual($0 as? ClusterWorkerCredentialError, .conflictingReplay) }
            try fixture.assertInstalled(enrollment, worker: worker)
            XCTAssertEqual(try worker.installedReceipt(for: enrollment.token, now: fixture.issuedAt), enrollment.receipt)
            let expiry = Date(timeIntervalSince1970: Double(enrollment.token.invitation.expiresAtMilliseconds) / 1_000)
            XCTAssertThrowsError(try worker.installedReceipt(for: enrollment.token, now: expiry)) {
                XCTAssertEqual($0 as? ClusterEnrollmentError, .expired)
            }
            let another = try fixture.authority().issue(nodeName: "different-worker", address: enrollment.token.invitation.nodeAddress)
            XCTAssertThrowsError(try worker.installedReceipt(for: another)) {
                XCTAssertEqual($0 as? ClusterWorkerCredentialError, .invalidAuthority)
            }
            let wrongKeychain = ClusterWorkerEnrollmentInstallation(store: fixture.workerStore, keychain: fixture.controlKeychain)
            XCTAssertThrowsError(try wrongKeychain.installedReceipt(for: enrollment.token, now: fixture.issuedAt))
        }
    }

    @MainActor
    func testJoinPreflightRejectsExpiredDeadlineAndInvalidBindingBeforePreparingKeys() async throws {
        let fixture = try WorkerInstallationFixture.create()
        defer { fixture.cleanup() }
        let policy = try Self.loopbackPolicy()
        let token = try fixture.authority().issue(nodeName: "worker-preflight", address: "127.0.0.1:\(policy.port)")
        let worker = fixture.worker()
        do {
            _ = try await ClusterEnrollmentQUICExchange.join(
                using: token, policy: policy, installation: worker,
                requestDeadline: ContinuousClock.now.advanced(by: .seconds(-1))
            )
            XCTFail("A past request deadline must refuse enrollment.")
        } catch {
            XCTAssertEqual(error as? ClusterQUICLinkError, .timedOut)
        }
        let mismatchedPort = try ClusterNodeListenerPolicy(
            interface: policy.interface, address: policy.address, port: policy.port == 1 ? 2 : 1,
            allowedPeerCIDRs: policy.allowedPeerCIDRs
        )
        do {
            _ = try await ClusterEnrollmentQUICExchange.join(using: token, policy: mismatchedPort, installation: worker)
            XCTFail("The invitation must match the configured listening port.")
        } catch {
            XCTAssertEqual(error as? ClusterQUICLinkError, .invalidEndpoint)
        }
        let unavailableInterface = try ClusterNodeListenerPolicy(
            interface: "lo9999", address: policy.address, port: policy.port, allowedPeerCIDRs: policy.allowedPeerCIDRs
        )
        do {
            _ = try await ClusterEnrollmentQUICExchange.join(using: token, policy: unavailableInterface, installation: worker)
            XCTFail("The configured instance of the local address must be available.")
        } catch {
            XCTAssertEqual(error as? ClusterNodeListenerError, .interfaceUnavailable)
        }
        try fixture.workerStore.withValidatedConnection(readOnly: true) { connection in
            XCTAssertEqual(try connection.query("SELECT COUNT(*) FROM cluster_worker_credential_owners"), [["0"]])
            XCTAssertEqual(try connection.query("SELECT COUNT(*) FROM cluster_membership"), [["0"]])
        }
    }

    @MainActor
    func testNativeEnrollmentRecoversCommittedReceiptOnTheSamePortAfterRestart() async throws {
        let fixture = try WorkerInstallationFixture.create()
        defer { fixture.cleanup() }
        let policy = try Self.loopbackPolicy()
        let authority = fixture.authority()
        let token = try authority.issue(nodeName: "node-native", address: "127.0.0.1:\(policy.port)")
        let invitation = token.invitation
        XCTAssertEqual(try authority.invitationsForDial(), [invitation])
        let worker = fixture.worker()
        let originalRequests = try worker.prepare(for: token)
        try fixture.workerStore.withValidatedConnection { connection in
            try connection.run("""
                CREATE TRIGGER abort_native_worker_membership BEFORE INSERT ON cluster_membership
                BEGIN SELECT RAISE(ABORT, 'worker membership interrupted over QUIC'); END
                """)
        }

        let listener = try await ClusterEnrollmentQUICListener.listen(policy: policy, invitation: invitation)
        let firstWorker = Task { try await Self.serveExistingListener(listener, token: token, requests: originalRequests, worker: worker) }
        do {
            try await ClusterEnrollmentQUICExchange.dial(invitation: invitation, authority: authority)
            XCTFail("Control must not report completed delivery without worker membership.")
        } catch {}
        var firstWorkerFailure: Error?
        do {
            _ = try await firstWorker.value
            XCTFail("The injected worker state write should fail.")
        } catch {
            firstWorkerFailure = error
        }
        await listener.shutdown()
        XCTAssertTrue(String(describing: firstWorkerFailure).contains("worker membership interrupted over QUIC"))
        XCTAssertThrowsError(try worker.activeIdentity(role: .nodeAgentServer))
        try fixture.workerStore.withValidatedConnection { connection in
            try connection.run("DROP TRIGGER abort_native_worker_membership")
        }

        let controlStore = SQLiteStateStore(configuration: fixture.controlStore.configuration)
        let restartedControl = fixture.authority(store: controlStore)
        let restartedWorker = ClusterWorkerEnrollmentInstallation(
            store: SQLiteStateStore(configuration: fixture.workerStore.configuration), keychain: fixture.workerKeychain
        )
        let state = ClusterEnrollmentRepository(store: controlStore)
        let now = try ClusterEnrollmentToken.milliseconds(Date())
        XCTAssertThrowsError(try state.available(tokenID: invitation.tokenID, nowMilliseconds: now))
        let originalReceipt = try state.recoverPublicReceipt(for: invitation, nowMilliseconds: now)
        XCTAssertEqual(try restartedControl.invitationsForDial(), [invitation])
        let resumedRequests = try restartedWorker.prepare(for: token)
        let originalKeys = try originalRequests.validatedPublicKeys(for: invitation)
        let resumedKeys = try resumedRequests.validatedPublicKeys(for: invitation)
        XCTAssertEqual(originalKeys.server, resumedKeys.server)
        XCTAssertEqual(originalKeys.client, resumedKeys.client)

        let joined = Task {
            try await ClusterEnrollmentQUICExchange.join(using: token, policy: policy, installation: restartedWorker)
        }
        defer { joined.cancel() }
        // The worker keeps its listener open when control disconnects before finishing an exchange.
        let dropped = try await Self.connectEventually(invitation: invitation, control: restartedControl)
        do {
            try await withQUICTimeout(.seconds(4)) {
                let stream = try await dropped.acceptWorkerStream()
                let offer = try await ClusterEnrollmentQUICExchange.Offer.receive(from: stream, operation: dropped.wireOperation())
                try offer.requireInvitation(invitation)
            }
        } catch {
            dropped.cancel()
            throw error
        }
        dropped.cancel()
        try await ClusterEnrollmentQUICExchange.dial(invitation: invitation, authority: restartedControl)
        let receipt = try await joined.value
        let replay = try await ClusterEnrollmentQUICExchange.join(
            using: token, policy: policy, installation: restartedWorker,
            requestDeadline: ContinuousClock.now.advanced(by: .seconds(2))
        )
        XCTAssertEqual(replay, receipt)
        XCTAssertEqual(receipt.membershipEpoch, originalReceipt.membershipEpoch)
        XCTAssertEqual(receipt.certificates.nodeAgentServerDER, originalReceipt.worker.serverDER)
        XCTAssertEqual(receipt.certificates.nodeAgentClientDER, originalReceipt.worker.clientDER)
        XCTAssertThrowsError(try state.recoverPublicReceipt(
            for: invitation, nowMilliseconds: invitation.expiresAtMilliseconds
        )) { XCTAssertEqual($0 as? ClusterEnrollmentStateError, .unavailableInvitation) }
        XCTAssertEqual(try restartedWorker.activeIdentity(role: .nodeAgentServer).credential.certificateDER, originalReceipt.worker.serverDER)
        XCTAssertEqual(try restartedWorker.activeIdentity(role: .nodeAgentClient).credential.certificateDER, originalReceipt.worker.clientDER)
        try controlStore.withValidatedConnection(readOnly: true) { connection in
            XCTAssertEqual(try connection.query("SELECT COUNT(*) FROM cluster_enrollment_public_receipts"), [["1"]])
            XCTAssertEqual(try connection.query("SELECT COUNT(*) FROM cluster_nodes WHERE role = 'worker'"), [["1"]])
        }
    }

    @MainActor
    func testNativeEnrollmentRejectsProofFromDifferentChannelBinding() async throws {
        let fixture = try WorkerInstallationFixture.create()
        defer { fixture.cleanup() }
        let policy = try Self.loopbackPolicy()
        let authority = fixture.authority()
        let token = try authority.issue(nodeName: "bound", address: "127.0.0.1:\(policy.port)")
        let requests = try fixture.worker().prepare(for: token)
        let listener = try await ClusterEnrollmentQUICListener.listen(policy: policy, invitation: token.invitation)
        let boundedWorker = Task {
            try await withQUICTimeout(.seconds(5)) {
                var links = listener.links.makeAsyncIterator()
                guard let link = await links.next() else { throw ClusterQUICLinkError.closed }
                defer { link.cancel() }
                let stream = try await link.openWorkerStream()
                let operation = try link.wireOperation()
                let offer = ClusterEnrollmentQUICExchange.Offer(invitation: token.invitation, requests: requests)
                try await offer.send(to: stream, operation: operation)
                let challenge = try await ClusterEnrollmentQUICExchange.Challenge.receive(from: stream, operation: operation)
                try challenge.requireInvitation(token.invitation)
                guard let controlMAC = challenge.controlProof else { throw ClusterEnrollmentWireError.invalidMessage }
                let actual = try requests.proofContext(channelBinding: link.channelBinding, challenge: challenge.nonce)
                try token.verify(proof: controlMAC, by: .control, context: actual)
                var differentBinding = link.channelBinding
                differentBinding[0] ^= 1
                let oldContext = try requests.proofContext(channelBinding: differentBinding, challenge: challenge.nonce)
                let detached = try token.proof(by: .worker, context: oldContext)
                try await ClusterEnrollmentQUICExchange.Proof(
                    tokenID: token.invitation.tokenID, mode: .issue, tokenMAC: detached, keyProof: nil
                ).send(to: stream, operation: operation)
                _ = try? await ClusterEnrollmentQUICExchange.Receipt.receive(from: stream, operation: operation)
            }
        }
        var denied: Error?
        do {
            try await ClusterEnrollmentQUICExchange.dial(invitation: token.invitation, authority: authority)
            XCTFail("Proof must be rejected outside the authenticated TLS connection.")
        } catch {
            denied = error
        }
        let workerResult = await boundedWorker.result
        await listener.shutdown()
        try workerResult.get()
        XCTAssertEqual(denied as? ClusterEnrollmentError, .invalidProof)
        XCTAssertEqual(try authority.invitationsForDial(), [token.invitation])
        XCTAssertThrowsError(try fixture.worker().activeIdentity(role: .nodeAgentServer))
    }

    private static func serveExistingListener(
        _ listener: ClusterEnrollmentQUICListener, token: ClusterEnrollmentToken, requests: ClusterWorkerCertificateRequests,
        worker: ClusterWorkerEnrollmentInstallation
    ) async throws -> ClusterWorkerEnrollmentReceipt {
        try await withQUICTimeout(.seconds(5)) {
            var links = listener.links.makeAsyncIterator()
            guard let link = await links.next() else { throw ClusterQUICLinkError.closed }
            defer { link.cancel() }
            return try await ClusterEnrollmentQUICExchange.exchangeAsWorker(
                over: link, token: token, requests: requests, installation: worker
            )
        }
    }

    private static func connectEventually(
        invitation: ClusterEnrollmentInvitation, control: ClusterEnrollmentAuthority
    ) async throws -> ClusterEnrollmentQUICLink {
        let identity = try control.controlClientIdentity()
        return try await withQUICTimeout(.seconds(5)) {
            while true {
                do {
                    return try await ClusterEnrollmentQUICLink.connect(
                        invitation: invitation, controlIdentity: identity, handshakeTimeout: .milliseconds(400)
                    )
                } catch {
                    try Task.checkCancellation()
                    try await Task.sleep(for: .milliseconds(40))
                }
            }
        }
    }

    static func loopbackPolicy() throws -> ClusterNodeListenerPolicy {
        let socket = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard socket >= 0 else { throw POSIXError(.EIO) }
        defer { close(socket) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        try withUnsafeMutablePointer(to: &address) { pointer in
            try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                guard Darwin.bind(socket, socketAddress, size) == 0,
                      Darwin.getsockname(socket, socketAddress, &size) == 0 else { throw POSIXError(.EIO) }
            }
        }
        return try ClusterNodeListenerPolicy(
            interface: "lo0", address: "127.0.0.1", port: UInt16(bigEndian: address.sin_port), allowedPeerCIDRs: ["127.0.0.1/32"]
        )
    }


    @MainActor
    func testWorkerResetStagesExactRemovalAndResumesAfterCredentialCleanup() async throws {
        var previousInteraction = DarwinBoolean(false)
        try XCTUnwrap(SecKeychainGetUserInteractionAllowed(&previousInteraction) == errSecSuccess ? true : nil)
        try XCTUnwrap(SecKeychainSetUserInteractionAllowed(false) == errSecSuccess ? true : nil)
        defer { XCTAssertEqual(SecKeychainSetUserInteractionAllowed(previousInteraction.boolValue), errSecSuccess) }
        let fixture = try WorkerInstallationFixture.create()
        defer { fixture.cleanup() }
        let worker = fixture.worker()
        let enrollment = try fixture.enroll(worker)
        try worker.install(enrollment.receipt, for: enrollment.token, matching: enrollment.requests,
                           authenticatedControl: enrollment.control, now: fixture.issuedAt)
        try fixture.assertInstalled(enrollment, worker: worker)
        let invitation = enrollment.token.invitation
        let foreignCluster = UUID(), foreignOwner = UUID()
        let keychain = ClusterCertificateKeychainStore(keychain: fixture.workerKeychain)
        let generation = try ClusterCertificateGeneration(UInt64(invitation.authorityGeneration))
        let node = ClusterNodeID(uuid: invitation.workerNodeUUID)
        _ = try keychain.prepareWorkerCertificateRequests(
            clusterID: ClusterID(uuid: foreignCluster), nodeID: node, generation: generation,
            owner: foreignOwner, createIfMissing: true
        )
        try fixture.workerStore.withValidatedConnection { connection in
            try connection.run("INSERT INTO cluster_worker_credential_owners VALUES (?, ?, ?, ?)", bindings: [
                .text(foreignOwner.uuidString.lowercased()), .text(foreignCluster.uuidString.lowercased()),
                .text(invitation.workerNodeUUID.uuidString.lowercased()), .int64(invitation.authorityGeneration)
            ])
        }

        let control = ClusterWorkerRemovalRepository(store: fixture.controlStore)
        let authority = try XCTUnwrap(control.controlAuthority())
        let intent = try control.revokeWorker(
            invitation.workerNodeUUID, authority: authority, operationUUID: UUID(), now: fixture.issuedAt
        )
        let reset = ClusterWorkerReset(store: fixture.workerStore, keychain: fixture.workerKeychain)
        let workerPeer = try enrollment.token.pinnedVerifier(authorityDER: enrollment.receipt.certificates.authorityDER).verify(
            peerCertificateDER: enrollment.receipt.certificates.nodeAgentClientDER,
            expectedIdentity: enrollment.token.certificateIdentity(node: invitation.workerNodeUUID, role: .nodeAgentClient),
            nowMilliseconds: UInt64(ClusterEnrollmentToken.milliseconds(fixture.issuedAt))
        )
        XCTAssertThrowsError(try reset.stageRemoval(intent, authenticatedControl: workerPeer, now: fixture.issuedAt)) {
            XCTAssertEqual($0 as? ClusterWorkerResetError, .removalAuthorityMismatch)
        }
        let state = ClusterWorkerResetRepository(store: fixture.workerStore)
        XCTAssertNil(try state.status())
        let staged = try reset.stageRemoval(intent, authenticatedControl: enrollment.control, now: fixture.issuedAt)
        XCTAssertEqual(staged.id, intent.id)
        XCTAssertNotNil(staged.removalProofSHA256)
        XCTAssertFalse(staged.completed)
        XCTAssertThrowsError(try worker.activeIdentity(role: .nodeAgentClient, now: fixture.issuedAt))
        let wrongConfirmation = String(repeating: staged.planSHA256.hasPrefix("a") ? "b" : "a", count: 64)
        XCTAssertThrowsError(try state.stageOffline(confirmation: wrongConfirmation)) {
            XCTAssertEqual($0 as? ClusterWorkerResetError, .confirmationMismatch)
        }
        XCTAssertEqual(try state.stageOffline(confirmation: staged.planSHA256), staged)
        let altered = ClusterWorkerRemovalIntent(
            id: intent.id, clusterUUID: intent.clusterUUID, controlNodeUUID: intent.controlNodeUUID, workerUUID: intent.workerUUID,
            authorityGeneration: intent.authorityGeneration, authoritySHA256: intent.authoritySHA256,
            previousEpoch: intent.previousEpoch, revokedEpoch: intent.revokedEpoch,
            revokedAtMilliseconds: intent.revokedAtMilliseconds + 1, activeLeaves: intent.activeLeaves, rotation: intent.rotation
        )
        XCTAssertThrowsError(try reset.stageRemoval(altered, authenticatedControl: enrollment.control, now: fixture.issuedAt))

        try fixture.workerStore.withValidatedConnection { connection in
            try connection.run("""
                CREATE TRIGGER test_reset_event_interrupted BEFORE INSERT ON event_ledger
                WHEN NEW.type = 'cluster.node.reset' BEGIN SELECT RAISE(ABORT, 'worker reset interrupted'); END
                """)
        }
        do {
            _ = try await reset.resumePending(runtime: noRuntime)
            XCTFail("Expected a durable completion interruption.")
        } catch {
            XCTAssertTrue(String(describing: error).contains("worker reset interrupted"), String(describing: error))
        }
        XCTAssertEqual(try state.status(), staged)
        XCTAssertEqual(try state.pendingPlan(for: staged).membership.nodeUUID, invitation.workerNodeUUID)
        XCTAssertTrue(try state.credentialOwners(for: staged).isEmpty)
        XCTAssertThrowsError(try keychain.prepareWorkerCertificateRequests(for: enrollment.token, createIfMissing: false))
        XCTAssertNoThrow(try keychain.prepareWorkerCertificateRequests(
            clusterID: ClusterID(uuid: foreignCluster), nodeID: node, generation: generation,
            owner: foreignOwner, createIfMissing: false
        ))
        try fixture.workerStore.withValidatedConnection { connection in
            XCTAssertEqual(try connection.query("SELECT owner_uuid FROM cluster_worker_credential_owners"),
                           [[foreignOwner.uuidString.lowercased()]])
            try connection.run("DROP TRIGGER test_reset_event_interrupted")
        }
        let reopened = ClusterWorkerReset(
            store: SQLiteStateStore(configuration: fixture.workerStore.configuration), keychain: fixture.workerKeychain
        )
        let resumed = try await reopened.resumePending(runtime: noRuntime)
        let completed = try XCTUnwrap(resumed)
        XCTAssertTrue(completed.completed)
        XCTAssertEqual(completed.id, staged.id)
        XCTAssertEqual(completed.removalProofSHA256, staged.removalProofSHA256)
        XCTAssertThrowsError(try reopened.preview())
        XCTAssertEqual(try reopened.stageRemoval(intent, authenticatedControl: enrollment.control, now: fixture.issuedAt), completed)
        XCTAssertThrowsError(try reopened.stageRemoval(altered, authenticatedControl: enrollment.control, now: fixture.issuedAt))
        XCTAssertEqual(try fixture.workerStore.events.loadAll().filter { $0.type == "cluster.node.reset" }.count, 1)
    }

    @MainActor
    func testRetainedHeartbeatDeliversExactRemovalWhileCapacityStreamIsBusy() async throws {
        let fixture = try WorkerInstallationFixture.create()
        defer { fixture.cleanup() }
        let worker = fixture.worker()
        let enrollment = try fixture.enroll(worker)
        try worker.install(enrollment.receipt, for: enrollment.token, matching: enrollment.requests,
                           authenticatedControl: enrollment.control, now: fixture.issuedAt)
        let node = enrollment.token.invitation.workerNodeUUID
        let roster = ClusterWorkerRemovalRepository(store: fixture.controlStore)
        let authority = try XCTUnwrap(roster.controlAuthority())
        let epoch = ClusterMembershipEpoch(UInt64(authority.membershipEpoch))
        let membership = ClusterWorkerMembershipRepository(store: fixture.workerStore)
        let credential = try membership.workerCredential()
        let server = try worker.serverTransport(for: credential, now: fixture.issuedAt)
        let (identity, trust) = try fixture.authority().controlTransportMaterial(for: authority)
        let adapter = try ClusterNodeAgentTransportSecurityAdapter(
            side: .client, clusterID: ClusterID(uuid: authority.clusterUUID), localNodeID: ClusterNodeID(uuid: authority.controlNodeUUID),
            peerNodeID: ClusterNodeID(uuid: node), peerGeneration: ClusterCertificateGeneration(UInt64(authority.authorityGeneration)),
            localIdentity: identity, trustBundle: trust, nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds()
        )
        let lifecycle = try ClusterCertificateLifecycle(
            metadataDirectory: ClusterCertificateLifecycle.controlMetadataDirectory(for: fixture.controlStore.configuration),
            keychain: fixture.controlKeychain
        )
        let (listener, port) = try await ClusterQUICListener.listenLoopbackForTests(adapter: server)
        defer { listener.cancel() }
        async let accepting: ClusterQUICLink = withQUICTimeout(.seconds(5)) {
            var links = listener.links.makeAsyncIterator()
            guard let link = await links.next() else { throw ClusterQUICLinkError.closed }
            return link
        }
        let control = try await ClusterQUICLink.connect(host: "127.0.0.1", port: port, adapter: adapter)
        defer { control.cancel() }
        let link = try await accepting
        guard case .client(let peer) = link.authenticatedPeer else { return XCTFail("Expected the enrolled control peer") }
        let reset = ClusterWorkerReset(store: fixture.workerStore, keychain: fixture.workerKeychain)
        let handler = ClusterWorkerRemovalHandler(reset: reset, runtime: noRuntime)
        let (sampleStarted, started) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        async let serving: Void = ClusterEnrolledHeartbeat.serve(
            on: link, timeout: .seconds(5),
            authorityForEpoch: { proposed in
                XCTAssertEqual(proposed, epoch)
                return try ClusterSessionAuthority(
                    clusterID: peer.peer.identity.clusterID, nodeID: peer.peer.identity.nodeID,
                    membershipEpoch: proposed, credentials: ClusterSessionCredentialCatalog([peer.sessionCredential]),
                    credentialGenerationAuthorizer: lifecycle
                )
            },
            sample: {
                started.yield(())
                try await Task.sleep(for: .seconds(20))
                throw ClusterQUICLinkError.timedOut
            },
            removal: handler
        )
        let session = try await ClusterEnrolledHeartbeat.establishControl(
            on: control, controlIdentity: adapter.localIdentity, membershipEpoch: epoch, timeout: .seconds(5)
        )
        defer { session.cancel() }
        let intent = try roster.revokeWorker(node, authority: authority, operationUUID: UUID(), now: fixture.issuedAt)
        let wrongEpoch = ClusterWorkerRemovalIntent(
            id: intent.id, clusterUUID: intent.clusterUUID, controlNodeUUID: intent.controlNodeUUID, workerUUID: intent.workerUUID,
            authorityGeneration: intent.authorityGeneration, authoritySHA256: intent.authoritySHA256,
            previousEpoch: intent.previousEpoch - 1, revokedEpoch: intent.previousEpoch,
            revokedAtMilliseconds: intent.revokedAtMilliseconds, activeLeaves: intent.activeLeaves, rotation: intent.rotation
        )
        do {
            try await withQUICTimeout(.seconds(2)) {
                try await ClusterWorkerRemovalWire.deliver(wrongEpoch, linkOperationUUID: session.clusterOperationUUID,
                                                           recorder: nil) {
                    try await session.openOperationStream(.workerRemoval, operation: wrongEpoch.id, priority: .control, authorize: {})
                }
            }
            XCTFail("Expected the worker to reject the wrong authenticated epoch")
        } catch {
            XCTAssertNotEqual(error as? ClusterQUICLinkError, .timedOut)
        }
        let state = ClusterWorkerResetRepository(store: fixture.workerStore)
        XCTAssertNil(try state.status())

        let capacity = Task { try await session.readCapacity(timeout: .seconds(10)) }
        defer { capacity.cancel() }
        try await withQUICTimeout(.seconds(2)) {
            var starts = sampleStarted.makeAsyncIterator()
            guard await starts.next() != nil else { throw ClusterQUICLinkError.closed }
        }
        var occupied: [ClusterQUICStream] = []
        for _ in 0..<3 {
            occupied.append(try await session.openStream())
        }
        defer { for stream in occupied { stream.cancel() } }
        do {
            _ = try await session.openStream()
            XCTFail("The ordinary streams must occupy all four local slots")
        } catch {
            XCTAssertEqual(error as? ClusterQUICLinkError, .streamLimit)
        }
        let copy = session
        session.fence()
        do {
            _ = try await copy.openStream()
            XCTFail("A session copy must share the removal fence")
        } catch {
            XCTAssertEqual(error as? ClusterEnrolledLinkError, .unauthorizedPeer)
        }
        for stream in occupied {
            do {
                try await stream.sendFrame(ClusterEnrolledHeartbeat.capacityHeader(session.clusterOperationUUID),
                                             maximumPayloadBytes: ClusterEnrolledHeartbeat.capacityHeaderBytes)
                XCTFail("Fencing must cancel already-open ordinary streams")
            } catch {
                XCTAssertEqual(error as? ClusterQUICLinkError, .closed)
            }
        }
        try await copy.removeWorker(intent, timeout: .seconds(2))
        try await serving
        XCTAssertFalse(handler.isAcknowledging)
        do {
            _ = try await capacity.value
            XCTFail("Removal must terminate the retained heartbeat")
        } catch {
            XCTAssertNotEqual(error as? ClusterQUICLinkError, .timedOut)
        }
        let staged = try XCTUnwrap(state.status())
        XCTAssertEqual(staged.id, intent.id)
        XCTAssertFalse(staged.completed)
        XCTAssertThrowsError(try membership.workerCredential())
        try await handler.resumePending()
        try await handler.resumePending()
        XCTAssertEqual(try state.status()?.id, intent.id)
        XCTAssertEqual(try state.status()?.completed, true)
        XCTAssertEqual(try fixture.workerStore.events.loadAll().filter { $0.type == "cluster.node.reset" }.count, 1)
    }

    @MainActor
    func testWorkerResetOfflineRefusesWrongConfirmationAndLeavesOneCompletionReceipt() async throws {
        let fixture = try WorkerInstallationFixture.create()
        defer { fixture.cleanup() }
        let worker = fixture.worker()
        let enrollment = try fixture.enroll(worker)
        try worker.install(enrollment.receipt, for: enrollment.token, matching: enrollment.requests,
                           authenticatedControl: enrollment.control, now: fixture.issuedAt)
        let reset = ClusterWorkerReset(store: fixture.workerStore, keychain: fixture.workerKeychain)
        let plan = try reset.preview()
        let confirmation = try plan.sha256()
        XCTAssertTrue(plan.targets.isEmpty)
        do {
            _ = try await reset.confirmOffline(planSHA256: String(repeating: "0", count: 64), runtime: noRuntime)
            XCTFail("Expected local confirmation mismatch.")
        } catch {
            XCTAssertEqual(error as? ClusterWorkerResetError, .confirmationMismatch)
        }
        XCTAssertNil(try ClusterWorkerResetRepository(store: fixture.workerStore).status())
        try fixture.assertInstalled(enrollment, worker: worker)

        let completed = try await reset.confirmOffline(planSHA256: confirmation, runtime: noRuntime)
        XCTAssertTrue(completed.completed)
        XCTAssertNil(completed.removalProofSHA256)
        let retry = try await reset.confirmOffline(planSHA256: confirmation, runtime: noRuntime)
        XCTAssertEqual(retry, completed)
        XCTAssertEqual(try fixture.workerStore.events.loadAll().filter { $0.type == "cluster.node.reset" }.count, 1)
        XCTAssertNotNil(try ClusterWorkerRemovalRepository(store: fixture.controlStore).controlAuthority())
    }

    func testWorkerResetPlansOnlyExactDurablePlacementAndRefusesIncompleteInventory() throws {
        try withWorkerInstallationFixture { fixture in
            let worker = fixture.worker()
            let enrollment = try fixture.enroll(worker)
            try worker.install(enrollment.receipt, for: enrollment.token, matching: enrollment.requests,
                               authenticatedControl: enrollment.control, now: fixture.issuedAt)
            let invitation = enrollment.token.invitation
            let project = UUID().uuidString.lowercased()
            let node = invitation.workerNodeUUID.uuidString.lowercased()
            let cluster = invitation.clusterUUID.uuidString.lowercased()
            let control = invitation.controlNodeUUID.uuidString.lowercased()
            let assignment = UUID().uuidString.lowercased()
            let placedID = HostwrightResourceUUID.legacy(kind: "cluster-placement", identifier: "\(project):app:0:\(node):2")
            let storedDigest = String(repeating: "a", count: 64)
            let placement = """
                {"projectUUID":"\(project)","replicas":[{"serviceName":"app","replicaIndex":0,"nodeUUID":"\(node)","epoch":2}]}
                """
            try fixture.workerStore.withValidatedConnection { connection in
                try connection.run("""
                    INSERT INTO projects (id, name, manifest_hash, created_at, updated_at)
                    VALUES ('project-reset', 'reset', ?, '2026-08-02T00:00:00Z', '2026-08-02T00:00:00Z')
                    """, bindings: [.text(storedDigest)])
                try connection.run("""
                    INSERT INTO cluster_accepted_assignments (
                        assignment_uuid, project_uuid, cluster_uuid, generation, fencing_token,
                        manifest_sha256, placement_map_sha256, node_plan_sha256
                    ) VALUES (?, ?, ?, 1, ?, ?, ?, ?)
                    """, bindings: [
                        .text(assignment), .text(project), .text(cluster), .text(UUID().uuidString.lowercased()),
                        .text(storedDigest), .text(storedDigest), .text(storedDigest)
                    ])
                try connection.run("""
                    INSERT INTO cluster_assignment_recovery_inputs (
                        assignment_uuid, cluster_uuid, node_uuid, control_node_uuid, authority_sha256, accepted_release,
                        cluster_operation_uuid, canonical_manifest, placement_map_json
                    ) VALUES (?, ?, ?, ?, ?, '0.0.3-dev.1', ?, 'version: 3', ?)
                    """, bindings: [
                        .text(assignment), .text(cluster), .text(node), .text(control), .text(invitation.authoritySHA256),
                        .text(UUID().uuidString.lowercased()), .text(placement)
                    ])
            }
            let resource = UUID().uuidString.lowercased()
            let fence = UUID().uuidString.lowercased()
            let now = "2026-08-02T00:00:00Z"
            for (id, service) in [("scoped", "app"), ("standalone", "other")] {
                let identity = RuntimeServiceIdentity(projectName: "reset", serviceName: service)
                try fixture.workerStore.ownership.upsert(OwnershipRecord(
                    id: id, resourceIdentifier: identity.legacyManagedResourceIdentifier, resourceType: "container",
                    projectID: "project-reset", serviceName: service, runtimeAdapter: RuntimeProviderID.appleContainerCLI.rawValue,
                    createdAt: now, observedAt: now, cleanupEligible: true, metadataJSONRedacted: "{}",
                    resourceUUID: id == "scoped" ? resource : UUID().uuidString.lowercased(),
                    projectResourceUUID: project, fencingToken: fence
                ))
            }
            try fixture.workerStore.withValidatedConnection { connection in
                try connection.run("""
                    UPDATE ownership_records SET node_uuid = ?, placement_id = ?, placement_epoch = 2 WHERE id = 'scoped'
                    """, bindings: [.text(node), .text(placedID)])
            }
            let state = ClusterWorkerResetRepository(store: fixture.workerStore)
            let plan = try state.preview()
            XCTAssertEqual(plan.targets.map(\.ownership.resourceUUID), [resource])
            let owned = try XCTUnwrap(plan.targets.first)
            XCTAssertEqual(owned.ownership.fencingToken, fence)
            XCTAssertEqual(owned.placementID, placedID)
            let inventory = try RuntimeInventoryBuilder.build(
                machine: RuntimeInventoryMachine(state: .running, operatingSystem: "macOS", architecture: "arm64",
                                                 runtimeVersion: "fixture", services: []),
                containers: [], images: [], networks: [], volumes: []
            )
            XCTAssertThrowsError(try ClusterWorkerReset.isRunning(owned, in: inventory)) {
                XCTAssertEqual($0 as? ClusterWorkerResetError, .cleanupIncomplete)
            }
            try fixture.workerStore.withValidatedConnection { connection in
                try connection.run("UPDATE ownership_records SET fencing_token = ? WHERE id = 'scoped'",
                                   bindings: [.text(UUID().uuidString.lowercased())])
            }
            XCTAssertThrowsError(try state.stageOffline(confirmation: plan.sha256())) {
                XCTAssertEqual($0 as? ClusterWorkerResetError, .confirmationMismatch)
            }
            XCTAssertNil(try state.status())
            try fixture.workerStore.withValidatedConnection { connection in
                try connection.run("UPDATE cluster_assignment_recovery_inputs SET placement_map_json = '{}'")
            }
            XCTAssertThrowsError(try state.preview()) {
                XCTAssertEqual($0 as? ClusterWorkerResetError, .cleanupIncomplete)
            }
        }
    }
}

private let noRuntime: ClusterWorkerReset.RuntimeResolver = { _ in throw ClusterWorkerResetError.cleanupIncomplete }

private struct WorkerInstallationFixture {
    struct Enrollment {
        let token: ClusterEnrollmentToken
        let requests: ClusterWorkerCertificateRequests
        let receipt: ClusterWorkerEnrollmentReceipt
        let control: ClusterCertificatePeer
    }

    let directory: URL
    let controlStore: SQLiteStateStore
    let workerStore: SQLiteStateStore
    let controlKeychain: SecKeychain
    let workerKeychain: SecKeychain
    let issuedAt: Date

    func authority(store: SQLiteStateStore? = nil) -> ClusterEnrollmentAuthority {
        ClusterEnrollmentAuthority(store: store ?? controlStore, keychain: controlKeychain)
    }

    static func create() throws -> Self {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "hostwright-worker-install-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        var keychains: [SecKeychain] = []
        do {
            let control = try makeKeychain(root.appendingPathComponent("control.keychain-db"))
            keychains.append(control)
            let worker = try makeKeychain(root.appendingPathComponent("worker.keychain-db"))
            keychains.append(worker)
            let controlStore = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
            let workerStore = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
            try controlStore.migrate()
            try workerStore.migrate()
            _ = try ClusterControlBootstrap(store: controlStore, keychain: control).initialize()
            let issuedAt = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
            return Self(
                directory: root, controlStore: controlStore, workerStore: workerStore,
                controlKeychain: control, workerKeychain: worker, issuedAt: issuedAt
            )
        } catch {
            for keychain in keychains { SecKeychainDelete(keychain) }
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }

    func cleanup() {
        SecKeychainDelete(workerKeychain)
        SecKeychainDelete(controlKeychain)
        try? FileManager.default.removeItem(at: directory)
    }

    func worker() -> ClusterWorkerEnrollmentInstallation {
        ClusterWorkerEnrollmentInstallation(store: workerStore, keychain: workerKeychain)
    }

    func enroll(_ worker: ClusterWorkerEnrollmentInstallation) throws -> Enrollment {
        let moment = issuedAt
        let authority = ClusterEnrollmentAuthority(store: controlStore, keychain: controlKeychain, clock: { moment })
        let token = try authority.issue(nodeName: "worker-install", address: "worker.local:8443")
        let requests = try worker.prepare(for: token, now: moment)
        let challenge = try authority.makeChallenge()
        let binding = try ClusterEnrollmentToken.newSecret()
        let proof = try token.proof(
            by: .worker, context: requests.proofContext(channelBinding: binding, challenge: challenge), now: moment
        )
        let receipt = try authority.enrollWorkerWithReceipt(
            tokenID: token.invitation.tokenID, proof: proof, requests: requests, channelBinding: binding, challenge: challenge
        )
        let lifecycle = try ClusterCertificateLifecycle(
            metadataDirectory: ClusterCertificateLifecycle.controlMetadataDirectory(for: controlStore.configuration),
            keychain: controlKeychain
        )
        let control = try lifecycle.identity(role: .nodeAgentClient, now: moment)
        let peer = try token.pinnedVerifier(authorityDER: receipt.certificates.authorityDER).verify(
            peerCertificateDER: control.credential.certificateDER,
            expectedIdentity: token.certificateIdentity(node: token.invitation.controlNodeUUID, role: .nodeAgentClient),
            nowMilliseconds: UInt64(ClusterEnrollmentToken.milliseconds(moment))
        )
        return Enrollment(token: token, requests: requests, receipt: receipt, control: peer)
    }

    func assertInstalled(_ enrollment: Enrollment, worker: ClusterWorkerEnrollmentInstallation) throws {
        let receipt = enrollment.receipt
        let identity = try ClusterWorkerMembershipRepository(store: workerStore).workerCredential()
        XCTAssertEqual(identity.clusterUUID, enrollment.token.invitation.clusterUUID)
        XCTAssertEqual(identity.nodeUUID, enrollment.token.invitation.workerNodeUUID)
        XCTAssertEqual(identity.controlNodeUUID, enrollment.token.invitation.controlNodeUUID)
        XCTAssertEqual(identity.membershipEpoch, receipt.membershipEpoch)
        XCTAssertEqual(identity.owner, enrollment.token.invitation.tokenID)
        XCTAssertEqual(identity.authorityDER, receipt.certificates.authorityDER)
        for (role, der) in [(ClusterCertificateRole.nodeAgentServer, receipt.certificates.nodeAgentServerDER),
                            (.nodeAgentClient, receipt.certificates.nodeAgentClientDER)] {
            let keyHandle = try worker.activeIdentity(role: role, now: issuedAt)
            XCTAssertEqual(keyHandle.credential.certificateDER, der)
            var privateKey: SecKey?
            XCTAssertEqual(SecIdentityCopyPrivateKey(keyHandle.identity, &privateKey), errSecSuccess)
            let key = try XCTUnwrap(privateKey)
            XCTAssertNil(SecKeyCopyExternalRepresentation(key, nil))
            let challenge = try ClusterEnrollmentToken.newSecret()
            let signature = try XCTUnwrap(SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, challenge as CFData, nil))
            let certificate = try XCTUnwrap(SecCertificateCreateWithData(nil, der as CFData))
            let publicKey = try XCTUnwrap(SecCertificateCopyKey(certificate))
            XCTAssertTrue(SecKeyVerifySignature(publicKey, .ecdsaSignatureMessageX962SHA256, challenge as CFData, signature, nil))
        }
    }
}

private func withWorkerInstallationFixture(_ test: (WorkerInstallationFixture) throws -> Void) throws {
    let fixture = try WorkerInstallationFixture.create()
    defer { fixture.cleanup() }
    try test(fixture)
}

private func makeKeychain(_ url: URL) throws -> SecKeychain {
    let password = Data(UUID().uuidString.utf8)
    var created: SecKeychain?
    let status = url.path.withCString { path in
        password.withUnsafeBytes { bytes in
            SecKeychainCreate(path, UInt32(bytes.count), bytes.baseAddress, false, nil, &created)
        }
    }
    XCTAssertEqual(status, errSecSuccess)
    let keychain = try XCTUnwrap(created)
    let unlocked = password.withUnsafeBytes { bytes in
        SecKeychainUnlock(keychain, UInt32(bytes.count), bytes.baseAddress, true)
    }
    XCTAssertEqual(unlocked, errSecSuccess)
    return keychain
}
