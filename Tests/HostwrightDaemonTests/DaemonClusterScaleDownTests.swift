import CryptoKit
import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightCommandTransport
import HostwrightControlPlane
import HostwrightCore
import HostwrightPolicy
import HostwrightReconciler
import HostwrightState
import Synchronization
@testable import HostwrightDaemon
import XCTest

final class DaemonClusterScaleDownTests: XCTestCase {
    private struct Reply: Decodable {
        let clusterPlanSHA256: String
        let operationUUID: UUID
        let manifestSHA256: String?
        let retryArguments: [String]?
    }

    func testScaleDownConfirmationRequiresRemovalPermissionInAdditionToUp() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-scale-down-policy-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SQLiteStateStore(path: root.appendingPathComponent("state.sqlite").path)
        try store.migrate()
        let project = UUID()
        let subject = "retirement-operator"
        let code = CodeIdentity(teamIdentifier: "TESTTEAM01", signingIdentifier: "hostwright-scale-down-policy-fixture",
            codeDirectoryHash: String(repeating: "a", count: 40), validationMode: .installedRequirement)
        let now = ISO8601DateFormatter().string(from: Date())
        let ownerCode = CodeIdentity(teamIdentifier: "TESTTEAM01", signingIdentifier: "hostwright-scale-down-policy-owner",
            codeDirectoryHash: String(repeating: "b", count: 40), validationMode: .installedRequirement)
        try store.controlIdentities.bootstrap(.init(subjectID: "owner", userID: 502, codeIdentity: ownerCode,
            declaredBySubjectID: "owner", declaredAt: now, updatedAt: now))
        try store.rbac.bootstrapDefaultRolesAndOwner(subjectID: "owner", timestamp: now)
        try store.controlIdentities.declare(.init(subjectID: subject, userID: 501, codeIdentity: code,
            declaredBySubjectID: "owner", declaredAt: now, updatedAt: now))
        let scope = RBACScope(kind: .project, identifier: project.uuidString.lowercased())
        func grant(_ verb: RBACVerb) throws {
            let role = "scale-down-\(verb.rawValue)"
            _ = try store.rbac.createCustomRole(.init(roleID: role, builtIn: false,
                rules: [.init(identifier: role, effect: .allow, resources: [.service], verbs: [verb], scope: scope)],
                createdBySubjectID: "owner", createdAt: now, updatedAt: now), actorSubjectID: "owner", timestamp: now)
            _ = try store.rbac.createBinding(.init(bindingID: role, subjectID: subject, roleID: role, scope: scope,
                createdBySubjectID: "owner", createdAt: now, updatedAt: now))
        }
        try grant(.start)
        let arguments = ["up", root.appendingPathComponent("hostwright.yaml").path, "--cluster", "--confirm-plan", String(repeating: "b", count: 64)]
        let route = try CLIControlRoute.classify(arguments: arguments).withAuthorizationScope(
            .init(projectIdentifier: project.uuidString.lowercased(), resourceIdentifier: nil))
        guard case .lifecycle(let options) = try CLICommand.parse(arguments: arguments) else { throw ClusterAssignmentStateError.invalidBinding }
        let caller = ClusterLifecycleCaller(request: .init(requestID: UUID().uuidString.lowercased(), operation: route.operation,
            timeoutMilliseconds: 30_000, body: route.requestBody()), actor: .init(identifier: subject, userID: 501, codeIdentityHash: code.codeDirectoryHash))
        let rbac = RBACAuthorizationEngine(repository: store.rbac)
        XCTAssertEqual(try rbac.authorize(subject: caller.actor, request: caller.request,
            authoritativeProjectIdentifier: project.uuidString.lowercased(), at: Date()).effect, .allow)
        let authorization = DaemonClusterInitialUpAuthorization(store: store, rbac: rbac, admission: .init(repository: store.admission))
        let fence = try authorization.scaleDownFence(options, project: project, caller: caller)
        XCTAssertThrowsError(try fence.validate()) { XCTAssertEqual(($0 as? HostwrightDiagnostic)?.code, .daemonDenied) }
        try grant(.delete)
        XCTAssertNoThrow(try fence.validate())
    }

    func testClusterUpScaleDownResumesTheSameAssignmentAfterReopen() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-cluster-scale-down-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let database = root.appendingPathComponent("control.sqlite").path
        let store = SQLiteStateStore(path: database)
        let workerStore = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        try store.migrate()
        try workerStore.migrate()
        let fixture = try MeasuredWorkerLink(controlStore: store)
        let authority = fixture.authority
        let subject = "retirement-owner"
        let code = CodeIdentity(teamIdentifier: "TESTTEAM01", signingIdentifier: "hostwright-scale-down-loopback",
            codeDirectoryHash: String(repeating: "a", count: 40), validationMode: .installedRequirement)
        let now = ISO8601DateFormatter().string(from: Date())
        try store.controlIdentities.bootstrap(.init(subjectID: subject, userID: 501, codeIdentity: code,
            declaredBySubjectID: subject, declaredAt: now, updatedAt: now))
        try store.rbac.bootstrapDefaultRolesAndOwner(subjectID: subject, timestamp: now)
        let actor = LocalSubject(identifier: subject, userID: 501, codeIdentityHash: code.codeDirectoryHash)
        let project = try XCTUnwrap(UUID(uuidString: HostwrightResourceUUID.legacy(kind: "project", identifier: "project-scale-down")))
        let manifest = """
            version: 3
            project: scale-down
            services:
              web:
                image: local/web:latest
                replicas: 2
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
            """
        let reduced = manifest.replacingOccurrences(of: "replicas: 2", with: "replicas: 1")
        let path = root.appendingPathComponent("hostwright.yaml").path
        let upPlan = String(repeating: "a", count: 64)
        let retirePlan = String(repeating: "b", count: 64)
        let controlKey = InMemoryAuditSigningKeyStore()
        let workerAudit = TamperEvidentAuditTrail(store: workerStore, keyStore: InMemoryAuditSigningKeyStore())
        let initialRequest = Mutex<ClusterWorkerPlanSliceRequest?>(nil)
        enum DroppedReply: Error { case afterRetirement }

        func controller(_ state: SQLiteStateStore, links: DaemonClusterControlLinks) -> DaemonClusterLifecycleCommand {
            .init(store: state, links: links, authorization: .init(store: state,
                rbac: RBACAuthorizationEngine(repository: state.rbac), admission: AdmissionPolicyEngine(repository: state.admission)),
                auditRecorder: TamperEvidentAuditTrail(store: state, keyStore: controlKey))
        }
        func call(_ daemon: DaemonClusterLifecycleCommand, text: String, confirmation: String? = nil) async throws -> (Int32, Reply) {
            let pin = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
            let arguments = ["up", path, "--cluster", "--json", "--manifest-sha256", pin] + (confirmation.map { ["--confirm-plan", $0] } ?? ["--dry-run"])
            let route = try CLIControlRoute.classify(arguments: arguments).withAuthorizationScope(
                .init(projectIdentifier: project.uuidString.lowercased(), resourceIdentifier: nil))
            guard case .lifecycle(let options) = try CLICommand.parse(arguments: arguments) else { throw ClusterAssignmentStateError.invalidBinding }
            let caller = ClusterLifecycleCaller(request: .init(requestID: UUID().uuidString.lowercased(), operation: route.operation,
                timeoutMilliseconds: 30_000, body: route.requestBody()), actor: actor)
            let result = try await daemon.run(options, text: text, subject: subject, caller: caller)
            return (result.exitCode, try JSONDecoder().decode(Reply.self, from: Data(result.standardOutput.utf8)))
        }
        func connect(_ session: ClusterEnrolledHeartbeat.ControlSession, timeout: Duration, state: SQLiteStateStore) async throws -> DaemonClusterControlLinks {
            let links = DaemonClusterControlLinks()
            let repository = ClusterWorkerRemovalRepository(store: state)
            let link = DaemonClusterControlLinks.Link(target: .init(nodeUUID: fixture.workerID, address: "127.0.0.1:4431",
                serverSHA256: session.worker.certificateSHA256), authority: authority, session: session)
            _ = try await DaemonClusterHeartbeats.registerMeasuredLink(link, repository: repository, roster: .init(store: state),
                                                                       links: links, events: state.events, timeout: timeout)
            return links
        }

        let lost = try await fixture.withTransport(workerStore: workerStore, planSlice: { request, _ in
            if request.command == .up { return upPlan }
            XCTAssertEqual(request.supersededStop?.retiresLocalPlacements, true)
            let offer = try XCTUnwrap(request.offer)
            let placement = try ClusterSupersededStopPlan.placementMap(offer.inputs, project: project)
            XCTAssertEqual(placement.replicas.map(\.replicaIndex), [0])
            return retirePlan
        }, executeSlice: { request, digest, _, requireLive in
            try requireLive()
            if request.command == .up {
                XCTAssertEqual(digest, upPlan)
                return .init(status: .succeeded, operationUUID: request.operationUUID, nodePlanSHA256: digest)
            }
            XCTAssertEqual(digest, retirePlan)
            initialRequest.withLock { $0 = request }
            throw DroppedReply.afterRetirement
        }, pressureProbe: NominalWorkerPressure(), workerExecutionAudit: workerAudit) { session, timeout, _, _ in
            let daemon = controller(store, links: try await connect(session, timeout: timeout, state: store))
            let (_, preview) = try await call(daemon, text: manifest)
            let (upCode, initial) = try await call(daemon, text: manifest, confirmation: preview.clusterPlanSHA256)
            XCTAssertEqual(upCode, 0)
            let (planCode, scaleDown) = try await call(daemon, text: reduced)
            XCTAssertEqual(planCode, 0)
            do {
                _ = try await call(daemon, text: reduced, confirmation: String(repeating: "f", count: 64))
                XCTFail("A different confirmation reached the worker.")
            } catch {
                XCTAssertEqual(error as? ClusterPlanCommitmentError, .confirmationMismatch)
            }
            XCTAssertNil(initialRequest.withLock { $0 })
            let (code, reply) = try await call(daemon, text: reduced, confirmation: scaleDown.clusterPlanSHA256)
            XCTAssertEqual(code, CLIExitCode.partialFailure.rawValue)
            XCTAssertEqual(reply.operationUUID, scaleDown.operationUUID)
            let retry = try XCTUnwrap(reply.retryArguments)
            guard case .lifecycle(let retryOptions) = try CLICommand.parse(arguments: retry) else {
                throw ClusterAssignmentStateError.invalidBinding
            }
            let pin = SHA256.hash(data: Data(reduced.utf8)).map { String(format: "%02x", $0) }.joined()
            XCTAssertEqual(retryOptions.manifestSHA256, pin)
            XCTAssertEqual(reply.manifestSHA256, pin)
            XCTAssertEqual(try ClusterInitialUpJournal(store: store).load(project: project)?.operationUUID, initial.operationUUID)
            return reply
        }

        let reopened = SQLiteStateStore(path: database)
        let attempts = Mutex(0)
        try await fixture.withTransport(workerStore: workerStore, planSlice: { _, _ in
            XCTFail("A confirmed scale-down resumed by planning again.")
            return retirePlan
        }, executeSlice: { request, digest, _, requireLive in
            try requireLive()
            let original = try XCTUnwrap(initialRequest.withLock { $0 })
            XCTAssertEqual(request.offer, original.offer)
            XCTAssertEqual(request.supersededStop, original.supersededStop)
            XCTAssertEqual(request.operationUUID, lost.operationUUID)
            XCTAssertEqual(digest, retirePlan)
            attempts.withLock { $0 += 1 }
            return .init(status: .alreadySucceeded, operationUUID: request.operationUUID, nodePlanSHA256: digest)
        }, pressureProbe: NominalWorkerPressure(), workerExecutionAudit: workerAudit) { session, timeout, _, _ in
            let daemon = controller(reopened, links: try await connect(session, timeout: timeout, state: reopened))
            for _ in 0..<2 {
                let (code, result) = try await call(daemon, text: reduced, confirmation: lost.clusterPlanSHA256)
                XCTAssertEqual(code, 0)
                XCTAssertEqual(result.operationUUID, lost.operationUUID)
                XCTAssertNil(result.retryArguments)
                XCTAssertEqual(result.manifestSHA256, lost.manifestSHA256)
            }
            let current = try XCTUnwrap(ClusterInitialUpJournal(store: reopened).load(project: project))
            XCTAssertEqual(current.operationUUID, lost.operationUUID)
            XCTAssertEqual(current.assignments[fixture.workerID]?.generation, 2)
            XCTAssertEqual(try ClusterSupersededStopPlan.placementMap(current.inputs, project: project).replicas.count, 1)
            XCTAssertEqual(attempts.withLock { $0 }, 1)
        }
    }
}
