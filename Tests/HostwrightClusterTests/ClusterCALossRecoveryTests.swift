import Foundation
import HostwrightClusterTestSupport
import HostwrightControlPlane
import HostwrightCore
import XCTest

@testable import HostwrightCluster
@testable import HostwrightState

final class ClusterCALossRecoveryTests: XCTestCase {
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
