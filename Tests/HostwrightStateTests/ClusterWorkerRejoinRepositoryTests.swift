import CryptoKit
import Foundation
import HostwrightCore
@testable import HostwrightState
import XCTest

final class ClusterWorkerRejoinRepositoryTests: XCTestCase {
    func testRejoinRecoversRetirementAndPreservesTheAcceptedAssignment() throws {
        try withWorker { worker in
            let old = try worker.membership.workerCredential()
            let oldAuthority = try worker.assignmentAuthority(epoch: old.membershipEpoch)
            let project = UUID()
            let operation = UUID()
            let inputs = try ClusterAssignmentRecoveryInputs(
                canonicalManifest: "version: 3\nproject: demo\n",
                canonicalPlacementMapJSON: """
                    {"projectUUID":"\(project.uuidString)","replicas":[{"epoch":1,"nodeUUID":"\(worker.node.uuidString)","replicaIndex":0,"serviceName":"api"}]}
                    """
            )
            let assignment = try ClusterAssignmentBinding(
                assignmentUUID: UUID(), projectUUID: project, generation: 12, fencingToken: UUID(),
                manifestSHA256: inputs.manifestSHA256, placementMapSHA256: inputs.placementMapSHA256,
                nodePlanSHA256: String(repeating: "f", count: 64)
            )
            let journal = ClusterWorkerAssignmentJournal(store: worker.store)
            XCTAssertEqual(try journal.accept(
                assignment, inputs: inputs, operationUUID: operation, authority: oldAuthority
            ), .accepted)
            let candidate = UUID()
            let unrelated = UUID()
            try worker.store.withValidatedConnection { connection in
                try worker.insertOwner(candidate, on: connection)
                try worker.insertOwner(unrelated, on: connection)
                try connection.run("""
                    INSERT INTO cluster_worker_certificate_rotation (singleton, rotation_uuid, previous_owner_uuid, requests_json, certificates_json)
                    VALUES (1, ?, ?, '{}', '{}')
                    """, bindings: [worker.key(candidate), worker.key(old.owner)])
                try connection.run("""
                    INSERT INTO event_ledger (id, timestamp, severity, type, source, message, payload_json_redacted)
                    VALUES ('rejoin-history', '2026-07-13T12:00:00Z', 'info', 'cluster.test', 'test', 'old event', '{}')
                    """)
            }

            let rejoin = worker.invitation(UUID(), rejoin: true)
            XCTAssertNil(try worker.membership.installedEnrollmentCredential(for: rejoin, nowMilliseconds: worker.expiry))
            try worker.membership.prepare(rejoin, nowMilliseconds: worker.expiry) { XCTAssertTrue($0) }

            XCTAssertThrowsError(try worker.install(rejoin, epoch: old.membershipEpoch, retire: { _ in XCTFail() }) {
                XCTFail("A stale receipt cannot activate credentials")
            }) { XCTAssertEqual($0 as? ClusterWorkerCredentialError, .invalidAuthority) }

            let foreignNode = UUID()
            try worker.store.withValidatedConnection { connection in
                try connection.run("UPDATE cluster_worker_credential_owners SET node_uuid = ? WHERE owner_uuid = ?",
                                   bindings: [worker.key(foreignNode), worker.key(candidate)])
            }
            XCTAssertThrowsError(try worker.install(rejoin, epoch: old.membershipEpoch + 1, retire: { _ in XCTFail() }) {
                XCTFail("An out-of-scope candidate cannot enter the cleanup transaction")
            }) { XCTAssertEqual($0 as? ClusterWorkerCredentialError, .missingPreparation) }
            try worker.store.withValidatedConnection { connection in
                try connection.run("UPDATE cluster_worker_credential_owners SET node_uuid = ? WHERE owner_uuid = ?",
                                   bindings: [worker.key(worker.node), worker.key(candidate)])
            }

            var retired: [UUID] = []
            XCTAssertThrowsError(try worker.install(rejoin, epoch: old.membershipEpoch + 1, retire: { owner in
                retired.append(owner)
                if owner == candidate { throw FixtureError.interruptedRetirement }
            })) { XCTAssertEqual($0 as? StateStoreError, .transactionFailed(message: "interruptedRetirement")) }
            XCTAssertEqual(retired, [old.owner, candidate])
            XCTAssertEqual(try worker.membership.workerCredential(), old)
            XCTAssertEqual(try worker.owners(), [old.owner, candidate, unrelated, rejoin.tokenID])

            retired.removeAll()
            let reopened = WorkerFixture(store: SQLiteStateStore(configuration: worker.store.configuration),
                                         cluster: worker.cluster, control: worker.control, node: worker.node)
            try reopened.install(rejoin, epoch: old.membershipEpoch + 1, retire: { retired.append($0) })
            XCTAssertEqual(retired, [old.owner, candidate])
            XCTAssertEqual(try reopened.owners(), [unrelated, rejoin.tokenID])
            let installed = try reopened.membership.workerCredential()
            XCTAssertEqual(installed.owner, rejoin.tokenID)
            XCTAssertEqual(installed.membershipEpoch, old.membershipEpoch + 1)
            XCTAssertEqual(installed.clusterUUID, old.clusterUUID)
            XCTAssertEqual(installed.nodeUUID, old.nodeUUID)
            XCTAssertEqual(installed.controlNodeUUID, old.controlNodeUUID)
            XCTAssertEqual(installed.generation, old.generation)
            XCTAssertEqual(installed.authorityDER, old.authorityDER)
            XCTAssertEqual(try reopened.membership.installedEnrollmentCredential(for: rejoin, nowMilliseconds: worker.expiry), installed)
            try reopened.membership.prepare(rejoin, nowMilliseconds: worker.expiry) { XCTAssertFalse($0) }
            try reopened.install(rejoin, epoch: installed.membershipEpoch, retire: { _ in XCTFail("Same-token replay retires nothing") })
            XCTAssertThrowsError(try reopened.install(rejoin, epoch: installed.membershipEpoch + 1)) {
                XCTAssertEqual($0 as? ClusterWorkerCredentialError, .conflictingReplay)
            }
            XCTAssertEqual(try journal.current(project: project)?.binding, assignment)
            XCTAssertEqual(try journal.current(project: project)?.inputs, inputs)
            XCTAssertThrowsError(try journal.accept(
                assignment, inputs: inputs, operationUUID: operation, authority: oldAuthority
            )) { XCTAssertEqual($0 as? ClusterAssignmentStateError, .invalidAuthority) }
            XCTAssertEqual(try journal.accept(
                assignment, inputs: inputs, operationUUID: operation,
                authority: reopened.assignmentAuthority(epoch: installed.membershipEpoch)
            ), .replayed)
            try reopened.store.withValidatedConnection(readOnly: true) { connection in
                XCTAssertTrue(try connection.query("SELECT 1 FROM cluster_worker_certificate_rotation").isEmpty)
                XCTAssertEqual(try connection.query("SELECT id FROM event_ledger WHERE id = 'rejoin-history'"), [["rejoin-history"]])
            }
        }
    }

    func testRejoinRefusesActiveForeignUnmarkedAndResetInvitationsBeforeKeyPreparation() throws {
        try withWorker { worker in
            let rejoin = worker.invitation(UUID(), rejoin: true)
            let remaining = worker.expiry - 1
            XCTAssertThrowsError(try worker.membership.prepare(rejoin, nowMilliseconds: remaining) { _ in XCTFail() }) {
                XCTAssertEqual($0 as? ClusterWorkerCredentialError, .invalidAuthority)
            }
            let candidates = [
                worker.invitation(UUID()),
                worker.invitation(UUID(), rejoin: true, cluster: UUID()),
                worker.invitation(UUID(), rejoin: true, control: UUID()),
                worker.invitation(UUID(), rejoin: true, node: UUID()),
                worker.invitation(UUID(), rejoin: true, fingerprint: String(repeating: "f", count: 64)),
                worker.invitation(UUID(), rejoin: true, generation: 2)
            ]
            for invalid in candidates {
                XCTAssertThrowsError(try worker.membership.prepare(invalid, nowMilliseconds: worker.expiry) { _ in XCTFail() }) {
                    XCTAssertEqual($0 as? ClusterWorkerCredentialError, .invalidAuthority)
                }
            }

            let original = try worker.membership.workerCredential()
            XCTAssertEqual(try worker.owners(), [original.owner])
            try worker.store.withValidatedConnection { connection in
                try connection.run("""
                    INSERT INTO cluster_worker_reset (singleton, reset_uuid, cluster_uuid, node_uuid, plan_sha256, removal_proof_sha256, completed)
                    VALUES (1, ?, ?, ?, ?, ?, 0)
                    """, bindings: [worker.key(UUID()), worker.key(worker.cluster), worker.key(worker.node),
                                    .text(String(repeating: "a", count: 64)), .text(String(repeating: "b", count: 64))])
            }
            XCTAssertThrowsError(try worker.membership.installedEnrollmentCredential(for: rejoin, nowMilliseconds: worker.expiry))
            try worker.store.withValidatedConnection { connection in
                try connection.run("UPDATE cluster_worker_reset SET completed = 1")
            }
            XCTAssertThrowsError(try worker.membership.prepare(rejoin, nowMilliseconds: worker.expiry) { _ in XCTFail() }) {
                XCTAssertEqual($0 as? ClusterWorkerCredentialError, .invalidAuthority)
            }
            XCTAssertEqual(try worker.owners(), [original.owner])
        }
    }

    func testExpiredInvitationRecoversOnlyItsPreviouslyPreparedOwner() throws {
        try withWorker { worker in
            let invitation = worker.invitation(UUID(), rejoin: true)
            let expiredAt = invitation.expiresAtMilliseconds
            let predecessor = try worker.membership.workerCredential()
            XCTAssertThrowsError(try worker.membership.prepare(
                invitation, nowMilliseconds: expiredAt, receiptOnly: true
            ) { _ in XCTFail("An expired invitation must never create an owner") }) {
                XCTAssertEqual($0 as? ClusterWorkerCredentialError, .missingPreparation)
            }
            XCTAssertEqual(try worker.owners(), [predecessor.owner])
            try worker.membership.prepare(invitation, nowMilliseconds: worker.expiry) { XCTAssertTrue($0) }
            XCTAssertThrowsError(try worker.membership.prepare(invitation, nowMilliseconds: expiredAt) { _ in XCTFail() })
            try worker.membership.prepare(invitation, nowMilliseconds: expiredAt, receiptOnly: true) { XCTAssertFalse($0) }
            try worker.membership.install(
                invitation, membershipEpoch: predecessor.membershipEpoch + 1,
                serverSHA256: String(repeating: "c", count: 64), clientSHA256: String(repeating: "d", count: 64),
                expiresAtMilliseconds: expiredAt + 60_000, authorityDER: worker.authorityDER,
                nowMilliseconds: expiredAt, receiptOnly: true, retireCredentialOwner: { XCTAssertEqual($0, predecessor.owner) }
            ) {}
            let recovered = try worker.membership.installedEnrollmentCredential(
                for: invitation, nowMilliseconds: expiredAt, receiptOnly: true
            )
            XCTAssertEqual(recovered?.owner, invitation.tokenID)
            XCTAssertEqual(recovered?.membershipEpoch, predecessor.membershipEpoch + 1)
            let recoveryLimit = try XCTUnwrap(invitation.rejoinReceiptExpiresAtMilliseconds)
            XCTAssertThrowsError(try worker.membership.installedEnrollmentCredential(
                for: invitation, nowMilliseconds: recoveryLimit, receiptOnly: true
            ))
        }
    }

    private enum FixtureError: Error { case interruptedRetirement }

    private func withWorker(_ test: (WorkerFixture) throws -> Void) throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("hostwright-worker-rejoin-\(UUID())")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: home) }
        let store = SQLiteStateStore(path: home.appendingPathComponent("state.sqlite").path)
        try store.migrate()
        let fixture = WorkerFixture(store: store, cluster: UUID(), control: UUID(), node: UUID())
        let initial = fixture.invitation(UUID())
        try fixture.membership.prepare(initial) { XCTAssertTrue($0) }
        try fixture.membership.install(
            initial, membershipEpoch: 7, serverSHA256: String(repeating: "a", count: 64),
            clientSHA256: String(repeating: "b", count: 64), expiresAtMilliseconds: fixture.expiry,
            authorityDER: fixture.authorityDER
        ) {}
        try test(fixture)
    }
}

private struct WorkerFixture {
    let store: SQLiteStateStore
    let cluster: UUID
    let control: UUID
    let node: UUID
    let expiry: Int64 = 1_000_000
    let authorityDER = Data("worker-rejoin-admission-authority-fixture".utf8)

    var membership: ClusterWorkerMembershipRepository { .init(store: store) }
    var fingerprint: String { SHA256.hash(data: authorityDER).map { String(format: "%02x", $0) }.joined() }

    func invitation(
        _ owner: UUID, rejoin: Bool? = nil, cluster: UUID? = nil, control: UUID? = nil, node: UUID? = nil,
        fingerprint: String? = nil, generation: Int64 = 1
    ) -> ClusterEnrollmentInvitation {
        let issue = expiry - 20
        return ClusterEnrollmentInvitation(
            tokenID: owner, clusterUUID: cluster ?? self.cluster, controlNodeUUID: control ?? self.control,
            workerNodeUUID: node ?? self.node, nodeName: "rejoin-worker", nodeAddress: "127.0.0.1:8443",
            authoritySHA256: fingerprint ?? self.fingerprint, authorityGeneration: generation,
            issuedAtMilliseconds: issue, expiresAtMilliseconds: issue + ClusterEnrollmentInvitation.lifetimeMilliseconds,
            rejoin: rejoin
        )
    }

    func install(
        _ invitation: ClusterEnrollmentInvitation, epoch: Int64,
        retire: ((UUID) throws -> Void)? = nil,
        activate: () throws -> Void = {}
    ) throws {
        try membership.install(
            invitation, membershipEpoch: epoch, serverSHA256: String(repeating: "c", count: 64),
            clientSHA256: String(repeating: "d", count: 64), expiresAtMilliseconds: expiry + 900_000,
            authorityDER: authorityDER, nowMilliseconds: expiry, retireCredentialOwner: retire,
            activateCredentials: activate
        )
    }

    func assignmentAuthority(epoch: Int64) throws -> ClusterWorkerAssignmentAuthority {
        try .init(
            clusterUUID: cluster, nodeUUID: node, controlNodeUUID: control, caSHA256: fingerprint,
            certificateGeneration: 1, membershipEpoch: epoch, controlRelease: HostwrightIdentity.version,
            expiresAt: Date().addingTimeInterval(120)
        )
    }

    func insertOwner(_ owner: UUID, on connection: SQLiteConnection) throws {
        try connection.run("""
            INSERT INTO cluster_worker_credential_owners(owner_uuid, cluster_uuid, node_uuid, authority_generation)
            VALUES (?, ?, ?, 1)
            """, bindings: [key(owner), key(cluster), key(node)])
    }

    func owners() throws -> Set<UUID> {
        try store.withValidatedConnection(readOnly: true) { connection in
            Set(try connection.query("SELECT owner_uuid FROM cluster_worker_credential_owners").compactMap {
                $0[0].flatMap(UUID.init(uuidString:))
            })
        }
    }

    func key(_ uuid: UUID) -> SQLiteValue { .text(uuid.uuidString.lowercased()) }
}
