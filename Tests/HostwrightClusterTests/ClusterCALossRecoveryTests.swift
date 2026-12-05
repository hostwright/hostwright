import Foundation
import HostwrightClusterTestSupport
import HostwrightControlPlane
import HostwrightCore
import XCTest

@testable import HostwrightCluster
@testable import HostwrightState

final class ClusterCALossRecoveryTests: XCTestCase {
    func testOlderControlBackupHoldsWorkersAndClearsTheWithdrawnSecretGrant() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hostwright-restore-hold-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let control = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        let worker = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        try control.migrate()
        try worker.migrate()
        let now = Date()
        let ca = try initializeControl(control, now: now)
        let enrollment = ClusterEnrollmentRepository(store: control)
        let offline = try enroll("offline", on: enrollment, ca: ca, now: now)
        let ahead = try enroll("ahead", on: enrollment, ca: ca, now: now)
        let membership = ClusterWorkerMembershipRepository(store: worker)
        try membership.prepare(ahead.invitation) { XCTAssertTrue($0) }
        try membership.install(
            ahead.invitation, membershipEpoch: ahead.epoch, serverSHA256: ahead.server, clientSHA256: ahead.client,
            expiresAtMilliseconds: ahead.expiry, authorityDER: ca.authority.certificateDER, activateCredentials: {}
        )
        let workerAuthority = try assignmentAuthority(for: membership.workerCredential(), now: now)
        let journal = ClusterWorkerAssignmentJournal(store: worker)
        let removal = ClusterWorkerRemovalRepository(store: control)
        let authority = try XCTUnwrap(removal.controlAuthority())
        let project = UUID()
        let manifest = "version: 3\nproject: demo\n"
        let placement = """
            {"projectUUID":"\(project.uuidString)","replicas":[{"epoch":1,"nodeUUID":"\(ahead.id.uuidString)","replicaIndex":0,"serviceName":"api"}]}
            """
        let inputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: manifest, canonicalPlacementMapJSON: placement)
        func recordAssignment(_ generation: Int64) throws -> (UUID, ClusterAssignmentBinding) {
            let operation = UUID()
            let binding = try ClusterAssignmentBinding(
                assignmentUUID: UUID(), projectUUID: project, generation: generation, fencingToken: UUID(),
                manifestSHA256: inputs.manifestSHA256, placementMapSHA256: inputs.placementMapSHA256,
                nodePlanSHA256: String(repeating: "a", count: 64)
            )
            try control.withValidatedConnection { connection in
                try connection.transaction {
                    try connection.run("""
                        INSERT INTO cluster_operation_groups (cluster_operation_uuid, project_uuid, cluster_plan_sha256,
                            direction, canonical_manifest, placement_map_json, node_outcomes_json)
                        VALUES (?, ?, ?, 'start', ?, ?, json_object(?, json_object('status', 'pending')))
                        """, bindings: [.text(uuidKey(operation)), .text(uuidKey(project)), .text(binding.nodePlanSHA256),
                                         .text(manifest), .text(placement), .text(uuidKey(ahead.id))])
                    try connection.run("""
                        INSERT INTO cluster_assignments (assignment_uuid, cluster_operation_uuid, project_uuid, node_uuid,
                            generation, fencing_token, slice_sha256, manifest_sha256, node_plan_sha256, state)
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 'pending')
                        """, bindings: [.text(uuidKey(binding.assignmentUUID)), .text(uuidKey(operation)),
                                         .text(uuidKey(project)), .text(uuidKey(ahead.id)), .int64(generation),
                                         .text(uuidKey(binding.fencingToken)), .text(inputs.placementMapSHA256),
                                         .text(inputs.manifestSHA256), .text(binding.nodePlanSHA256)])
                }
            }
            XCTAssertEqual(try journal.accept(binding, inputs: inputs, operationUUID: operation, authority: workerAuthority), .accepted)
            return (operation, binding)
        }

        for member in [ahead, offline] {
            try removal.requireActiveWorker(member.id, authority: authority, presentedLeaf: .server(member.server), now: now)
        }
        try control.withValidatedConnection {
            try $0.run("INSERT INTO cluster_secret_policy VALUES (?, ?, ?, 1)",
                       bindings: [.text(uuidKey(ahead.id)), .text(uuidKey(project)), .int64(authority.membershipEpoch)])
        }
        let (originalOperation, _) = try recordAssignment(1)
        let maintenance = try StateMaintenanceService(store: control)
        let backup = try maintenance.createBackup()
        try control.withValidatedConnection { connection in
            try connection.transaction {
                try connection.run("UPDATE cluster_assignments SET state = 'executed' WHERE cluster_operation_uuid = ?",
                                   bindings: [.text(uuidKey(originalOperation))])
                try connection.run("""
                    UPDATE cluster_operation_groups SET node_outcomes_json = json_object(?, json_object('status', 'executed'))
                    WHERE cluster_operation_uuid = ?
                    """, bindings: [.text(uuidKey(ahead.id)), .text(uuidKey(originalOperation))])
            }
        }
        let (newerOperation, newerBinding) = try recordAssignment(2)
        try control.withValidatedConnection {
            try $0.run("UPDATE cluster_secret_policy SET allowed = 0 WHERE node_uuid = ?",
                       bindings: [.text(uuidKey(ahead.id))])
            XCTAssertEqual(try $0.query("SELECT allowed FROM cluster_secret_policy"), [["0"]])
        }
        let revoked = try removal.revokeWorker(offline.id, authority: authority, operationUUID: UUID(), now: now)
        let newerAuthority = try XCTUnwrap(removal.controlAuthority())
        XCTAssertEqual(newerAuthority.membershipEpoch, revoked.revokedEpoch)
        XCTAssertThrowsError(try removal.requireActiveWorker(
            offline.id, authority: newerAuthority, presentedLeaf: .server(offline.server), now: now
        )) { XCTAssertEqual($0 as? ClusterWorkerRemovalError, .workerDenied) }

        let plan = try maintenance.restorePlan(backupID: backup.backupID)
        _ = try maintenance.restore(backupID: backup.backupID, confirmationToken: plan.confirmationToken)
        let reopened = SQLiteStateStore(configuration: control.configuration)
        let restored = ClusterWorkerRemovalRepository(store: reopened)
        XCTAssertNil(try restored.controlAuthority())
        for member in [ahead, offline] {
            for leaf in [ClusterWorkerRemovalRepository.PresentedLeaf.server(member.server), .client(member.client)] {
                XCTAssertThrowsError(try restored.requireActiveWorker(member.id, authority: authority, presentedLeaf: leaf, now: now)) {
                    XCTAssertEqual($0 as? ClusterWorkerRemovalError, .controlUnavailable)
                }
            }
        }
        try reopened.withValidatedConnection(readOnly: true) {
            XCTAssertEqual(try $0.query("SELECT membership_epoch, recovery_hold FROM cluster_identity"),
                           [[String(authority.membershipEpoch), "1"]])
            XCTAssertEqual(try $0.query("SELECT name, requires_reauthorization FROM cluster_nodes WHERE role = 'worker' ORDER BY name"),
                           [["ahead", "1"], ["offline", "1"]])
            XCTAssertTrue(try $0.query("SELECT 1 FROM cluster_secret_policy").isEmpty)
            XCTAssertEqual(try $0.query("SELECT cluster_operation_uuid, generation, state FROM cluster_assignments"),
                           [[uuidKey(originalOperation), "1", "unreachable"]])
        }
        let resumedWorker = ClusterWorkerAssignmentJournal(store: SQLiteStateStore(configuration: worker.configuration))
        let current = try XCTUnwrap(resumedWorker.current(project: project))
        XCTAssertEqual(current.binding, newerBinding)
        XCTAssertEqual(current.clusterOperationUUID, newerOperation)

        let inventory = ClusterRestoreInventoryRepository(store: reopened)
        let requests = try inventory.pendingRequests(now: now)
        XCTAssertEqual(Set(requests.map(\.workerNodeUUID)), [ahead.id, offline.id])
        let request = try XCTUnwrap(requests.first { $0.workerNodeUUID == ahead.id })
        let credential = try membership.workerCredential()
        let page = try ClusterWorkerRestoreInventoryRepository(store: worker).page(
            for: request, credential: credential, now: now
        )
        XCTAssertEqual(page.entries, [newerBinding])
        XCTAssertNil(page.nextProjectUUID)
        let peer = ClusterNodeRepository.AuthenticatedWorker(
            clusterUUID: credential.clusterUUID, nodeUUID: ahead.id,
            certificateGeneration: credential.generation, authoritySHA256: credential.authoritySHA256,
            presentedLeaf: .server(ahead.server)
        )
        try inventory.record(page, expected: request, authenticatedWorker: peer, now: now)

        let release = ClusterRestoreReleaseRepository(store: reopened)
        let proof = try release.authority(recovery: request.recoveryUUID)
        XCTAssertThrowsError(try release.release(proof: proof, acknowledgeOffline: [])) {
            XCTAssertEqual($0 as? ClusterRestoreReleaseError, .incompleteInventory)
        }
        _ = try release.release(proof: proof, acknowledgeOffline: [offline.id])
        let heldAuthority = try XCTUnwrap(restored.controlAuthority())
        XCTAssertThrowsError(try restored.requireActiveWorker(
            ahead.id, authority: heldAuthority, presentedLeaf: .server(ahead.server), now: now
        )) { XCTAssertEqual($0 as? ClusterWorkerRemovalError, .workerDenied) }
        XCTAssertThrowsError(try release.reauthorize(node: offline.id, expectedServerSHA256: offline.server, proof: proof, now: now)) {
            XCTAssertEqual($0 as? ClusterRestoreReleaseError, .unavailableWorker)
        }
        _ = try release.reauthorize(node: ahead.id, expectedServerSHA256: ahead.server, proof: proof, now: now)
        let resumedAuthority = try XCTUnwrap(restored.controlAuthority())
        try restored.requireActiveWorker(ahead.id, authority: resumedAuthority, presentedLeaf: .server(ahead.server), now: now)
        XCTAssertThrowsError(try restored.requireActiveWorker(
            offline.id, authority: resumedAuthority, presentedLeaf: .server(offline.server), now: now
        )) { XCTAssertEqual($0 as? ClusterWorkerRemovalError, .workerDenied) }
        XCTAssertTrue(try reopened.withValidatedConnection(readOnly: true) {
            try $0.query("SELECT 1 FROM cluster_secret_policy")
        }.isEmpty)
    }

    func testReplacementCARequiresResetAndFencesRetainedAssignmentsForTheSameProject() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hostwright-control-ca-loss-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let originalControl = SQLiteStateStore(path: root.appendingPathComponent("original.sqlite").path)
        let replacementControl = SQLiteStateStore(path: root.appendingPathComponent("replacement.sqlite").path)
        let worker = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        for store in [originalControl, replacementControl, worker] { try store.migrate() }

        let now = Date()
        let originalCA = try initializeControl(originalControl, now: now)
        let original = try enroll("worker", on: ClusterEnrollmentRepository(store: originalControl), ca: originalCA, now: now)
        let membership = ClusterWorkerMembershipRepository(store: worker)
        func install(_ member: Member, ca: RotationLoopbackCA) throws {
            try membership.prepare(member.invitation) { XCTAssertTrue($0) }
            try membership.install(
                member.invitation, membershipEpoch: member.epoch, serverSHA256: member.server, clientSHA256: member.client,
                expiresAtMilliseconds: member.expiry, authorityDER: ca.authority.certificateDER, activateCredentials: {}
            )
        }
        try install(original, ca: originalCA)
        let originalCredential = try membership.workerCredential()
        let project = try XCTUnwrap(UUID(uuidString: HostwrightResourceUUID.legacy(kind: "project", identifier: "project-demo")))
        let journal = ClusterWorkerAssignmentJournal(store: worker)
        func assignment(for member: Member, generation: Int64) throws -> (ClusterAssignmentRecoveryInputs, ClusterAssignmentBinding) {
            let inputs = try ClusterAssignmentRecoveryInputs(
                canonicalManifest: "version: 3\nproject: demo\n",
                canonicalPlacementMapJSON: """
                    {"projectUUID":"\(project.uuidString)","replicas":[{"epoch":1,"nodeUUID":"\(member.id.uuidString)","replicaIndex":0,"serviceName":"api"}]}
                    """
            )
            let binding = try ClusterAssignmentBinding(
                assignmentUUID: UUID(), projectUUID: project, generation: generation, fencingToken: UUID(),
                manifestSHA256: inputs.manifestSHA256, placementMapSHA256: inputs.placementMapSHA256,
                nodePlanSHA256: String(repeating: "a", count: 64)
            )
            return (inputs, binding)
        }
        let originalAuthority = try assignmentAuthority(for: originalCredential, now: now)
        let (originalInputs, originalAssignment) = try assignment(for: original, generation: 2)
        let originalOperation = UUID()
        XCTAssertEqual(try journal.accept(
            originalAssignment, inputs: originalInputs, operationUUID: originalOperation, authority: originalAuthority
        ), .accepted)
        XCTAssertThrowsError(try ClusterControlIdentityRepository(store: originalControl).initialize(
            productVersion: HostwrightIdentity.version, hasPersistedCredentials: { false }, recover: { cluster, node in
                XCTAssertEqual(cluster, original.invitation.clusterUUID)
                XCTAssertEqual(node, original.invitation.controlNodeUUID)
                return nil
            }, create: { _, _ in
                XCTFail("The existing control store must not replace its missing CA")
                throw ClusterIdentityBootstrapError.invalidCredential
            }
        )) { XCTAssertEqual($0 as? ClusterIdentityBootstrapError, .credentialsUnavailable) }

        let newCA = try initializeControl(replacementControl, now: now)
        let replacement = try enroll("worker", on: ClusterEnrollmentRepository(store: replacementControl), ca: newCA, now: now)
        XCTAssertNotEqual(replacement.invitation.clusterUUID, original.invitation.clusterUUID)
        XCTAssertNotEqual(newCA.authority.certificateSHA256, originalCA.authority.certificateSHA256)
        XCTAssertThrowsError(try membership.prepare(replacement.invitation) { _ in
            XCTFail("The existing worker membership must prevent credential preparation under another CA")
        }) { XCTAssertEqual($0 as? ClusterWorkerCredentialError, .invalidAuthority) }
        XCTAssertEqual(try membership.workerCredential(), originalCredential)

        let reset = ClusterWorkerResetRepository(store: worker)
        let plan = try reset.preview()
        XCTAssertTrue(plan.targets.isEmpty)
        let staged = try reset.stageOffline(confirmation: plan.sha256())
        XCTAssertThrowsError(try reset.finish(staged, now: now)) {
            XCTAssertEqual($0 as? ClusterWorkerResetError, .cleanupIncomplete)
        }
        let owners = try reset.credentialOwners(for: staged)
        XCTAssertEqual(owners.map(\.id), [originalCredential.owner])
        for owner in owners { try reset.recordCredentialRemoval(owner, reset: staged) }
        try reset.finish(staged, now: now)
        XCTAssertEqual(try reset.status()?.completed, true)
        try install(replacement, ca: newCA)
        let installed = try membership.workerCredential()
        XCTAssertEqual(installed.clusterUUID, replacement.invitation.clusterUUID)
        XCTAssertEqual(installed.nodeUUID, replacement.id)
        XCTAssertEqual(installed.authoritySHA256, newCA.authority.certificateSHA256)
        let reopened = ClusterWorkerAssignmentJournal(store: SQLiteStateStore(configuration: worker.configuration))
        XCTAssertNil(try reopened.current(project: project))
        XCTAssertThrowsError(try reopened.accept(
            originalAssignment, inputs: originalInputs, operationUUID: originalOperation, authority: originalAuthority
        )) {
            XCTAssertEqual($0 as? ClusterAssignmentStateError, .invalidAuthority)
        }

        let replacementAuthority = try assignmentAuthority(for: installed, now: now)
        let (replacementInputs, replacementAssignment) = try assignment(for: replacement, generation: 1)
        let replacementOperation = UUID()
        XCTAssertEqual(try reopened.accept(
            replacementAssignment, inputs: replacementInputs, operationUUID: replacementOperation, authority: replacementAuthority
        ), .accepted)
        XCTAssertEqual(try reopened.accept(
            replacementAssignment, inputs: replacementInputs, operationUUID: replacementOperation, authority: replacementAuthority
        ), .replayed)
        XCTAssertEqual(try reopened.current(project: project)?.binding, replacementAssignment)

        do {
            try await reopened.withCurrent(originalAssignment, operationUUID: originalOperation, authority: replacementAuthority) { _ in
                XCTFail("The new authority cannot execute a retained assignment from the retired cluster.")
            }
            XCTFail("The retired assignment must be stale.")
        } catch let error as ClusterAssignmentStateError {
            XCTAssertEqual(error, .staleAssignment)
        }
        XCTAssertEqual(try worker.withValidatedConnection(readOnly: true) {
            try $0.query("""
                SELECT cluster_uuid, generation, fencing_token FROM cluster_accepted_assignments
                WHERE project_uuid = ? ORDER BY generation DESC
                """, bindings: [.text(uuidKey(project))])
        }, [
            [uuidKey(originalCredential.clusterUUID), "2", uuidKey(originalAssignment.fencingToken)],
            [uuidKey(installed.clusterUUID), "1", uuidKey(replacementAssignment.fencingToken)]
        ])
    }

    private struct Member {
        let invitation: ClusterEnrollmentInvitation
        let epoch: Int64
        let server: String
        let client: String
        let expiry: Int64

        var id: UUID { invitation.workerNodeUUID }
    }

    private func initializeControl(_ store: SQLiteStateStore, now: Date) throws -> RotationLoopbackCA {
        var created: RotationLoopbackCA?
        _ = try ClusterControlIdentityRepository(store: store).initialize(
            productVersion: HostwrightIdentity.version, hasPersistedCredentials: { false }, recover: { _, _ in nil }
        ) { cluster, node in
            let ca = try RotationLoopbackCA(cluster: ClusterID(uuid: cluster), generation: ClusterCertificateGeneration(1), now: now) {
                ClusterCertificateIdentityHandle(identity: $0, certificateChain: $1, credential: $2)
            }
            created = ca
            return try ClusterControlCertificate(clusterUUID: cluster, nodeUUID: node, generation: 1, authorityDER: ca.authority.certificateDER)
        }
        return try XCTUnwrap(created)
    }

    private func enroll(_ name: String, on enrollment: ClusterEnrollmentRepository, ca: RotationLoopbackCA, now: Date) throws -> Member {
        let timestamp = try ClusterEnrollmentToken.milliseconds(now)
        let secretDigest = ClusterEnrollmentToken.digest(Data(UUID().uuidString.utf8))
        let invitation = try enrollment.reserve(
            tokenID: UUID(), secretSHA256: secretDigest, nodeName: name, nodeAddress: "127.0.0.1:8443", nowMilliseconds: timestamp,
            verifyAuthority: { XCTAssertEqual($0.authoritySHA256, ca.authority.certificateSHA256) }, saveSecret: {}
        )
        let node = ClusterNodeID(uuid: invitation.workerNodeUUID)
        let server = try ca.leaf(node: node, role: .nodeAgentServer, lifetime: 3_600, now: now)
        let client = try ca.leaf(node: node, role: .nodeAgentClient, lifetime: 3_600, now: now)
        let result = try enrollment.enroll(invitation, secretSHA256: secretDigest, nowMilliseconds: { timestamp }) {
            try .init(authorityDER: ca.authority.certificateDER, serverDER: server.handle.credential.certificateDER,
                      clientDER: client.handle.credential.certificateDER, leafExpiresAtMilliseconds: ClusterEnrollmentToken.milliseconds(server.expiry))
        }
        return Member(invitation: invitation, epoch: result.membershipEpoch, server: server.handle.credential.certificateSHA256,
                      client: client.handle.credential.certificateSHA256, expiry: result.worker.leafExpiresAtMilliseconds)
    }

    private func assignmentAuthority(
        for credential: ClusterWorkerMembershipRepository.Credential, now: Date
    ) throws -> ClusterWorkerAssignmentAuthority {
        try ClusterWorkerAssignmentAuthority(
            clusterUUID: credential.clusterUUID, nodeUUID: credential.nodeUUID, controlNodeUUID: credential.controlNodeUUID,
            caSHA256: credential.authoritySHA256, certificateGeneration: credential.generation,
            membershipEpoch: credential.membershipEpoch, controlRelease: HostwrightIdentity.version,
            expiresAt: now.addingTimeInterval(300)
        )
    }

    private func uuidKey(_ id: UUID) -> String { id.uuidString.lowercased() }
}
