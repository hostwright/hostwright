import CryptoKit
import Foundation
@testable import HostwrightState
import XCTest

final class ClusterExpiredWorkerReenrollmentTests: XCTestCase {
    func testRejoinPreservesPlacementAndReplaysOneExactReceipt() throws {
        try withStore { store, fixture in
            let repository = ClusterEnrollmentRepository(store: store)
            let invitation = try fixture.reserve(in: repository)
            XCTAssertTrue(invitation.isRejoin)
            XCTAssertEqual(invitation.workerNodeUUID, fixture.worker)
            XCTAssertEqual(invitation.nodeAddress, fixture.address)
            XCTAssertEqual(invitation.clusterUUID, fixture.cluster)
            XCTAssertEqual(try repository.workerUUID(named: "Worker"), fixture.worker)
            XCTAssertNil(try repository.workerUUID(named: fixture.worker.uuidString))
            XCTAssertNil(try repository.workerUUID(named: "control"))
            XCTAssertThrowsError(try fixture.reserve(in: repository)) {
                XCTAssertEqual($0 as? ClusterEnrollmentStateError, .unavailableName)
            }
            XCTAssertEqual(try repository.available(tokenID: invitation.tokenID, nowMilliseconds: fixture.now).invitation, invitation)
            XCTAssertEqual(try repository.invitationsForDial(nowMilliseconds: fixture.now, after: nil, excluding: []), [invitation])

            let signed = try fixture.signedWorker()
            var secretRemovals = 0
            let result = try repository.enroll(
                invitation, secretSHA256: fixture.secret, nowMilliseconds: { fixture.now + 1 },
                consumeRejoinSecret: { secretRemovals += 1 }
            ) {
                signed
            }
            XCTAssertEqual(result.membershipEpoch, 8)
            XCTAssertEqual(secretRemovals, 1)
            for now in [fixture.now + 2, fixture.now + 3] {
                let replay = try repository.recoverPublicReceipt(for: invitation, nowMilliseconds: now)
                XCTAssertEqual(replay.membershipEpoch, result.membershipEpoch)
                XCTAssertEqual(replay.worker.authorityDER, signed.authorityDER)
                XCTAssertEqual(replay.worker.serverDER, signed.serverDER)
                XCTAssertEqual(replay.worker.clientDER, signed.clientDER)
            }
            XCTAssertThrowsError(try repository.enroll(
                invitation, secretSHA256: fixture.secret, nowMilliseconds: { fixture.now + 3 },
                consumeRejoinSecret: { XCTFail("Replay attempted to delete the invitation again") }
            ) {
                XCTFail("A consumed invitation signed a second pair")
                return signed
            }) { XCTAssertEqual($0 as? ClusterEnrollmentStateError, .unavailableInvitation) }
            XCTAssertEqual(try repository.invitationsForDial(nowMilliseconds: fixture.now + 3, after: nil, excluding: []), [invitation])
            XCTAssertEqual(try repository.invitationsForDial(nowMilliseconds: fixture.now + 3, after: nil, excluding: [invitation.tokenID]), [])
            let events = try store.events.loadAll().filter { $0.type == "cluster.node.rejoined" }
            XCTAssertEqual(events.count, 1)
            let event = try XCTUnwrap(events.first)
            let payload = try XCTUnwrap(ClusterEventPayload.decode(event))
            XCTAssertEqual(payload.nodeUUID, fixture.worker)
            XCTAssertNotEqual(payload.clusterOperationUUID, invitation.tokenID)
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(event.payloadJSONRedacted.utf8)) as? [String: String])
            XCTAssertEqual(Set(fields.keys), ["clusterOperationUUID", "nodeUUID"])

            let remover = ClusterWorkerRemovalRepository(store: store)
            let authority = try XCTUnwrap(remover.controlAuthority())
            XCTAssertEqual(authority.membershipEpoch, 8)
            XCTAssertThrowsError(try remover.requireActiveWorker(
                fixture.worker, authority: authority, presentedLeaf: .server(Fixture.digest(fixture.oldServer)), now: fixture.date
            ))
            XCTAssertNoThrow(try remover.requireActiveWorker(
                fixture.worker, authority: authority, presentedLeaf: .server(Fixture.digest(signed.serverDER)), now: fixture.date
            ))
            try store.withValidatedConnection(readOnly: true) { connection in
                XCTAssertEqual(try connection.query("SELECT COUNT(*) FROM cluster_nodes WHERE role = 'worker'"), [["2"]])
                XCTAssertEqual(try connection.query("""
                    SELECT name, address, labels_json, taints_json, cordoned, condition, last_heartbeat_at_ms,
                           capacity_sha256, capacity_report_json, capacity_received_at_ms
                    FROM cluster_nodes WHERE node_uuid = ?
                    """, bindings: [Fixture.key(fixture.worker)]), [[
                        "worker", fixture.address, "{\"zone\":\"local\"}", "[]", "1", "Unknown", nil, nil, nil, nil
                    ]])
                XCTAssertEqual(try connection.query("SELECT assignment_uuid, node_uuid, generation, state FROM cluster_assignments"), [[
                    Fixture.text(fixture.assignment), Fixture.text(fixture.worker), "5", "executed"
                ]])
                XCTAssertEqual(try connection.query("SELECT project_uuid, node_uuid FROM cluster_volume_bindings"), [[
                    Fixture.text(fixture.project), Fixture.text(fixture.worker)
                ]])
                XCTAssertEqual(try connection.query("SELECT node_uuid FROM cluster_control_certificate_rotations"), [[Fixture.text(fixture.peer)]])
                XCTAssertEqual(try connection.query("SELECT COUNT(*) FROM cluster_enrollment_public_receipts"), [["1"]])
                XCTAssertEqual(try connection.query("PRAGMA foreign_key_check"), [])
            }
        }
    }

    func testRejoinRequiresExpiryAndCurrentAuthorityThroughoutReservation() throws {
        try withStore { store, fixture in
            let repository = ClusterEnrollmentRepository(store: store)
            XCTAssertThrowsError(try fixture.reserve(in: repository, now: fixture.now - 1)) {
                XCTAssertEqual($0 as? ClusterEnrollmentStateError, .unavailableName)
            }
            XCTAssertThrowsError(try fixture.reserve(in: repository, rejoin: false, address: fixture.address)) {
                XCTAssertEqual($0 as? ClusterEnrollmentStateError, .unavailableName)
            }
            for (deny, restore) in [
                ("revoked_at_ms = 1", "revoked_at_ms = NULL"),
                ("requires_reauthorization = 1", "requires_reauthorization = 0"),
                ("certificate_generation = 2", "certificate_generation = 1")
            ] {
                try fixture.updateWorker(in: store, set: deny)
                XCTAssertThrowsError(try fixture.reserve(in: repository)) {
                    XCTAssertEqual($0 as? ClusterEnrollmentStateError, .unavailableName)
                }
                try fixture.updateWorker(in: store, set: restore)
            }

            XCTAssertThrowsError(try repository.reserve(
                tokenID: UUID(), secretSHA256: fixture.secret, nodeName: "worker", nodeAddress: nil,
                nowMilliseconds: fixture.now, rejoin: true, expectedWorkerUUID: UUID(),
                verifyAuthority: { _ in XCTFail("A different worker must be refused before verifying credentials.") },
                saveSecret: { XCTFail("A different worker must not obtain an invitation secret.") }
            )) { XCTAssertEqual($0 as? ClusterEnrollmentStateError, .unavailableName) }
            let updatedAddress = "192.0.2.22:9443"
            let invitation = try repository.reserve(
                tokenID: UUID(), secretSHA256: fixture.secret, nodeName: "worker", nodeAddress: updatedAddress,
                nowMilliseconds: fixture.now, rejoin: true, expectedWorkerUUID: fixture.worker,
                verifyAuthority: { _ in }, saveSecret: {}
            )
            XCTAssertEqual(invitation.nodeAddress, updatedAddress)
            try fixture.updateWorker(in: store, set: "leaf_expires_at_ms = \(fixture.now + 50_000)")
            XCTAssertThrowsError(try repository.available(tokenID: invitation.tokenID, nowMilliseconds: fixture.now))
            XCTAssertEqual(try repository.invitationsForDial(nowMilliseconds: fixture.now, after: nil, excluding: []), [])
            try fixture.updateWorker(in: store, set: "leaf_expires_at_ms = \(fixture.now)")

            try store.withValidatedConnection { connection in
                try connection.run("UPDATE cluster_identity SET recovery_hold = 1 WHERE singleton = 1")
            }
            XCTAssertThrowsError(try repository.available(tokenID: invitation.tokenID, nowMilliseconds: fixture.now)) {
                XCTAssertEqual($0 as? ClusterEnrollmentStateError, .controlUnavailable)
            }
            try store.withValidatedConnection { connection in
                try connection.run("""
                    UPDATE cluster_identity SET recovery_hold = 0, ca_certificate_sha256 = ? WHERE singleton = 1
                    """, bindings: [.text(Fixture.digest(Data("different authority".utf8)))])
            }
            XCTAssertThrowsError(try repository.enroll(
                invitation, secretSHA256: fixture.secret, nowMilliseconds: { fixture.now }, consumeRejoinSecret: {}
            ) {
                XCTFail("A stale authority signed a replacement")
                return try fixture.signedWorker()
            }) { XCTAssertEqual($0 as? ClusterEnrollmentStateError, .unavailableInvitation) }
            XCTAssertEqual(try repository.invitationsForDial(nowMilliseconds: fixture.now, after: nil, excluding: []), [])
        }
    }

    func testRejoinRejectsPredecessorLeafWithoutConsumingReservationAndKeepsLegacyEncoding() throws {
        try withStore { store, fixture in
            let repository = ClusterEnrollmentRepository(store: store)
            let invitation = try fixture.reserve(in: repository)
            XCTAssertThrowsError(try repository.enroll(
                invitation, secretSHA256: fixture.secret, nowMilliseconds: { fixture.now }, consumeRejoinSecret: {}
            ) {
                try fixture.signedWorker(server: fixture.oldServer)
            }) { XCTAssertEqual($0 as? ClusterEnrollmentStateError, .invalidReservation) }
            XCTAssertEqual(try repository.available(tokenID: invitation.tokenID, nowMilliseconds: fixture.now).invitation, invitation)
            XCTAssertEqual(try ClusterWorkerRemovalRepository(store: store).controlAuthority()?.membershipEpoch, 7)

            try repository.withdraw(invitation, removeSecret: {})
            XCTAssertThrowsError(try repository.available(tokenID: invitation.tokenID, nowMilliseconds: fixture.now))
            let ordinary = try repository.reserve(
                tokenID: UUID(), secretSHA256: fixture.secret, nodeName: "new-worker", nodeAddress: fixture.address,
                nowMilliseconds: fixture.now, verifyAuthority: { _ in }, saveSecret: {}
            )
            XCTAssertNil(ordinary.rejoin)
            XCTAssertFalse(ordinary.isRejoin)
            let encoded = try JSONEncoder().encode(ordinary)
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            XCTAssertNil(fields["rejoin"])
            XCTAssertEqual(try JSONDecoder().decode(ClusterEnrollmentInvitation.self, from: encoded), ordinary)
            XCTAssertNotEqual(ordinary.workerNodeUUID, fixture.worker)
        }
    }

    func testExpiredRejoinReceiptSurvivesPruningUntilItsFirstHeartbeat() throws {
        try withStore { store, fixture in
            let repository = ClusterEnrollmentRepository(store: store)
            let invitation = try fixture.reserve(in: repository)
            let signed = try fixture.signedWorker()
            let committed = try repository.enroll(
                invitation, secretSHA256: fixture.secret, nowMilliseconds: { fixture.now }, consumeRejoinSecret: {}
            ) { signed }
            let now = invitation.expiresAtMilliseconds
            XCTAssertFalse(invitation.isCurrent(at: now))
            XCTAssertTrue(invitation.allowsRejoinReceipt(at: now))
            let deadline = try XCTUnwrap(invitation.rejoinReceiptExpiresAtMilliseconds)
            XCTAssertEqual(deadline, now + Int64(ClusterEnrollmentInvitation.workerLeafValidity * 1_000))
            XCTAssertEqual(invitation.dialRetryExpiresAtMilliseconds, deadline)
            XCTAssertTrue(invitation.allowsRejoinReceipt(at: deadline - 1))
            XCTAssertFalse(invitation.allowsRejoinReceipt(at: deadline))
            XCTAssertFalse(invitation.allowsRejoinReceipt(at: invitation.issuedAtMilliseconds - 1))

            let reopened = ClusterEnrollmentRepository(store: SQLiteStateStore(path: store.path))
            try reopened.pruneExpired(at: now) { _ in XCTFail("Prune repeated rejoin secret deletion") }
            XCTAssertEqual(try reopened.invitationsForDial(nowMilliseconds: now, after: nil, excluding: []), [invitation])
            XCTAssertEqual(try reopened.invitationsForDial(nowMilliseconds: now, after: invitation.tokenID, excluding: []), [])
            XCTAssertEqual(try reopened.invitationsForDial(nowMilliseconds: now, after: nil, excluding: [invitation.tokenID]), [])
            XCTAssertThrowsError(try reopened.available(tokenID: invitation.tokenID, nowMilliseconds: now))
            let recovered = try reopened.recoverPublicReceipt(for: invitation, nowMilliseconds: now)
            XCTAssertEqual(recovered.membershipEpoch, committed.membershipEpoch)
            XCTAssertEqual(recovered.worker.serverDER, signed.serverDER)
            XCTAssertEqual(recovered.worker.clientDER, signed.clientDER)

            try fixture.updateWorker(in: store, set: "last_heartbeat_at_ms = \(now)")
            XCTAssertEqual(try reopened.invitationsForDial(nowMilliseconds: now, after: nil, excluding: []), [])
            XCTAssertThrowsError(try reopened.recoverPublicReceipt(for: invitation, nowMilliseconds: now))
            try reopened.pruneExpired(at: now) { _ in XCTFail("Retiring a rejoin receipt repeated secret deletion") }
            try store.withValidatedConnection(readOnly: true) { connection in
                XCTAssertEqual(try connection.query("SELECT COUNT(*) FROM cluster_join_tokens"), [["0"]])
                XCTAssertEqual(try connection.query("SELECT COUNT(*) FROM cluster_enrollment_public_receipts"), [["0"]])
                XCTAssertEqual(try connection.query("SELECT membership_epoch FROM cluster_identity"), [["8"]])
            }
        }
    }

    func testExpiredRejoinReceiptRequiresCurrentRosterPinsAndLeaf() throws {
        try withStore { store, fixture in
            let repository = ClusterEnrollmentRepository(store: store)
            let invitation = try fixture.reserve(in: repository)
            let signed = try fixture.signedWorker()
            _ = try repository.enroll(
                invitation, secretSHA256: fixture.secret, nowMilliseconds: { fixture.now }, consumeRejoinSecret: {}
            ) { signed }
            let now = invitation.expiresAtMilliseconds
            for (deny, restore) in [
                ("revoked_at_ms = 1", "revoked_at_ms = NULL"),
                ("requires_reauthorization = 1", "requires_reauthorization = 0"),
                ("certificate_generation = 2", "certificate_generation = 1"),
                ("address = '192.0.2.50:9443'", "address = '\(fixture.address)'"),
                ("name = 'other-worker'", "name = 'worker'"),
                ("server_certificate_sha256 = '\(Fixture.digest(fixture.oldServer))'",
                 "server_certificate_sha256 = '\(Fixture.digest(signed.serverDER))'"),
                ("client_certificate_sha256 = '\(Fixture.digest(fixture.oldClient))'",
                 "client_certificate_sha256 = '\(Fixture.digest(signed.clientDER))'")
            ] {
                try fixture.updateWorker(in: store, set: deny)
                XCTAssertThrowsError(try repository.recoverPublicReceipt(for: invitation, nowMilliseconds: now), deny)
                try fixture.updateWorker(in: store, set: restore)
            }
            try store.withValidatedConnection { connection in
                try connection.run("UPDATE cluster_identity SET recovery_hold = 1 WHERE singleton = 1")
            }
            XCTAssertThrowsError(try repository.recoverPublicReceipt(for: invitation, nowMilliseconds: now)) {
                XCTAssertEqual($0 as? ClusterEnrollmentStateError, .controlUnavailable)
            }
            try store.withValidatedConnection { connection in
                try connection.run("UPDATE cluster_identity SET recovery_hold = 0 WHERE singleton = 1")
            }
            let leafExpiry = signed.leafExpiresAtMilliseconds
            XCTAssertNoThrow(try repository.recoverPublicReceipt(for: invitation, nowMilliseconds: leafExpiry - 1))
            XCTAssertThrowsError(try repository.recoverPublicReceipt(for: invitation, nowMilliseconds: leafExpiry))
            XCTAssertEqual(try repository.invitationsForDial(nowMilliseconds: leafExpiry, after: nil, excluding: []), [])
            try repository.pruneExpired(at: leafExpiry) { _ in XCTFail("Leaf expiry repeated rejoin secret deletion") }
            try store.withValidatedConnection(readOnly: true) { connection in
                XCTAssertEqual(try connection.query("SELECT COUNT(*) FROM cluster_enrollment_public_receipts"), [["0"]])
            }
            XCTAssertNoThrow(try fixture.reserve(in: repository, now: leafExpiry))
        }
    }

    func testFailedRejoinSecretRemovalRollsBackAndOrdinaryReceiptStillExpiresAtTokenTTL() throws {
        try withStore { store, fixture in
            let repository = ClusterEnrollmentRepository(store: store)
            let rejoin = try fixture.reserve(in: repository)
            let signed = try fixture.signedWorker()
            XCTAssertThrowsError(try repository.enroll(
                rejoin, secretSHA256: fixture.secret, nowMilliseconds: { fixture.now },
                consumeRejoinSecret: { throw ClusterEnrollmentStateError.invalidReservation }
            ) { signed }) { XCTAssertEqual($0 as? ClusterEnrollmentStateError, .invalidReservation) }
            XCTAssertEqual(try repository.available(tokenID: rejoin.tokenID, nowMilliseconds: fixture.now).invitation, rejoin)
            XCTAssertEqual(try ClusterWorkerRemovalRepository(store: store).controlAuthority()?.membershipEpoch, 7)
            XCTAssertFalse(try store.events.loadAll().contains { $0.type == "cluster.node.rejoined" })

            let ordinarySecret = String(repeating: "9", count: 64)
            let ordinary = try repository.reserve(
                tokenID: UUID(), secretSHA256: ordinarySecret, nodeName: "new-worker", nodeAddress: fixture.address,
                nowMilliseconds: fixture.now, verifyAuthority: { _ in }, saveSecret: {}
            )
            _ = try repository.enroll(ordinary, secretSHA256: ordinarySecret, nowMilliseconds: { fixture.now }) { signed }
            XCTAssertFalse(try store.events.loadAll().contains { $0.type == "cluster.node.rejoined" })
            let now = ordinary.expiresAtMilliseconds
            XCTAssertNoThrow(try repository.recoverPublicReceipt(for: ordinary, nowMilliseconds: now - 1))
            XCTAssertFalse(ordinary.allowsRejoinReceipt(at: now))
            XCTAssertThrowsError(try repository.recoverPublicReceipt(for: ordinary, nowMilliseconds: now))
            XCTAssertThrowsError(try repository.recoverPublicReceipt(for: rejoin, nowMilliseconds: now))
            XCTAssertEqual(try repository.invitationsForDial(nowMilliseconds: now, after: nil, excluding: []), [])
            var removed: Set<UUID> = []
            try repository.pruneExpired(at: now) { removed.insert($0) }
            XCTAssertEqual(removed, [rejoin.tokenID, ordinary.tokenID])
        }
    }

    private func withStore(_ exercise: (SQLiteStateStore, Fixture) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hostwright-reenrollment-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SQLiteStateStore(path: directory.appendingPathComponent("control.sqlite").path)
        try store.migrate()
        let fixture = Fixture()
        try store.withValidatedConnection { connection in
            try connection.transaction { try fixture.install(on: connection) }
        }
        try exercise(store, fixture)
    }

    private struct Fixture {
        let cluster = UUID(), control = UUID(), worker = UUID(), peer = UUID(), project = UUID(), assignment = UUID(), operation = UUID()
        let now: Int64 = 1_800_000_000_000
        let address = "192.0.2.10:9443"
        let secret = String(repeating: "a", count: 64)
        let ca = Data("authority".utf8), oldServer = Data("old server".utf8), oldClient = Data("old client".utf8)

        var date: Date { Date(timeIntervalSince1970: Double(now) / 1_000) }

        func reserve(
            in repository: ClusterEnrollmentRepository, rejoin: Bool = true, address: String? = nil, now: Int64? = nil
        ) throws -> ClusterEnrollmentInvitation {
            try repository.reserve(
                tokenID: UUID(), secretSHA256: secret, nodeName: "worker", nodeAddress: address, nowMilliseconds: now ?? self.now,
                rejoin: rejoin, verifyAuthority: { _ in }, saveSecret: {}
            )
        }

        func signedWorker(server: Data = Data("new server".utf8)) throws -> ClusterEnrollmentRepository.SignedWorker {
            try .init(authorityDER: ca, serverDER: server, clientDER: Data("new client".utf8), leafExpiresAtMilliseconds: now + 2_000_000)
        }

        func updateWorker(in store: SQLiteStateStore, set expression: String) throws {
            try store.withValidatedConnection { connection in
                try connection.run("UPDATE cluster_nodes SET \(expression) WHERE node_uuid = ?", bindings: [Self.key(worker)])
            }
        }

        func install(on connection: SQLiteConnection) throws {
            try connection.run("""
                INSERT INTO cluster_nodes (node_uuid, name, role, condition, versions_json, certificate_generation)
                VALUES (?, 'control', 'control', 'Ready', '{}', 1)
                """, bindings: [Self.key(control)])
            try connection.run("""
                INSERT INTO cluster_identity (
                    singleton, cluster_uuid, control_node_uuid, membership_epoch, ca_certificate_der_base64,
                    ca_certificate_sha256, certificate_generation
                ) VALUES (1, ?, ?, 7, ?, ?, 1)
                """, bindings: [Self.key(cluster), Self.key(control), .text(ca.base64EncodedString()), .text(Self.digest(ca))])
            try connection.run("""
                INSERT INTO cluster_nodes (
                    node_uuid, name, address, role, condition, versions_json, certificate_generation, leaf_expires_at_ms,
                    server_certificate_sha256, client_certificate_sha256, labels_json, taints_json, cordoned,
                    last_heartbeat_at_ms, capacity_sha256, capacity_report_json, capacity_received_at_ms
                ) VALUES (?, 'worker', ?, 'worker', 'Ready', '{}', 1, ?, ?, ?, '{"zone":"local"}', '[]', 1, ?, ?, '{}', ?)
                """, bindings: [
                    Self.key(worker), .text(address), .int64(now), .text(Self.digest(oldServer)), .text(Self.digest(oldClient)),
                    .int64(now - 1), .text(secret), .int64(now - 1)
                ])
            let previousServer = Self.digest(oldServer), previousClient = Self.digest(oldClient)
            try connection.run("""
                INSERT INTO cluster_nodes (
                    node_uuid, name, address, role, condition, versions_json, certificate_generation, leaf_expires_at_ms,
                    server_certificate_sha256, client_certificate_sha256
                ) VALUES (?, 'peer', '192.0.2.11:9443', 'worker', 'Ready', '{}', 1, ?, ?, ?)
                """, bindings: [Self.key(peer), .int64(now + 20_000), .text(previousServer), .text(previousClient)])
            for node in [worker, peer] {
                try connection.run("""
                    INSERT INTO cluster_control_certificate_rotations (
                        node_uuid, rotation_uuid, authority_generation, requests_sha256, previous_server_sha256,
                        previous_client_sha256, server_sha256, client_sha256, expires_at_ms, certificates_json
                    ) VALUES (?, ?, 1, ?, ?, ?, ?, ?, ?, '{}')
                    """, bindings: [
                        Self.key(node), Self.key(UUID()), .text(secret), .text(previousServer), .text(previousClient),
                        .text(String(repeating: "b", count: 64)), .text(String(repeating: "c", count: 64)), .int64(now + 40_000)
                    ])
            }
            try connection.run("""
                INSERT INTO cluster_operation_groups (
                    cluster_operation_uuid, project_uuid, cluster_plan_sha256, direction,
                    canonical_manifest, placement_map_json, node_outcomes_json
                ) VALUES (?, ?, ?, 'start', 'version: 3', '{}', '{}')
                """, bindings: [Self.key(operation), Self.key(project), .text(secret)])
            try connection.run("""
                INSERT INTO cluster_assignments (
                    assignment_uuid, cluster_operation_uuid, project_uuid, node_uuid, generation,
                    fencing_token, slice_sha256, manifest_sha256, node_plan_sha256, state
                ) VALUES (?, ?, ?, ?, 5, ?, ?, ?, ?, 'executed')
                """, bindings: [
                    Self.key(assignment), Self.key(operation), Self.key(project), Self.key(worker), Self.key(UUID()),
                    .text(secret), .text(secret), .text(secret)
                ])
            try connection.run("""
                INSERT INTO cluster_volume_bindings (project_uuid, volume_name, node_uuid) VALUES (?, 'workspace', ?)
                """, bindings: [Self.key(project), Self.key(worker)])
        }

        static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
        static func text(_ uuid: UUID) -> String { uuid.uuidString.lowercased() }
        static func key(_ uuid: UUID) -> SQLiteValue { .text(text(uuid)) }
    }
}
