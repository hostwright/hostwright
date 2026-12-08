import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightCommandTransport
import HostwrightControlPlane
import HostwrightCore
import HostwrightObservability
import HostwrightPolicy
import HostwrightRuntime
@testable import HostwrightState
import Synchronization
import XCTest
@testable import HostwrightDaemon

final class DaemonClusterImagePullTests: XCTestCase {
    func testWorkerDoesNotStartImagePreparationAfterAuthorizationChangesDuringAcceptanceAudit() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hw-image-audit-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SQLiteStateStore(path: directory.appendingPathComponent("state.sqlite").path)
        try store.migrate()
        let authorized = Mutex(true)
        let audit = ClusterReadAuditHook(
            trail: TamperEvidentAuditTrail(store: store, keyStore: InMemoryAuditSigningKeyStore())
        ) { event in
            if event.reasonCode == "cluster.image.pull.accepted" { authorized.withLock { $0 = false } }
        }
        let request = try ClusterWorkerImagePullRequest(
            nodeUUID: UUID(), reference: "registry.invalid/fixture@sha256:\(String(repeating: "b", count: 64))",
            platform: "linux/arm64", provider: .automatic
        )
        do {
            _ = try await DaemonClusterWorkerImagePull.prepare(request, control: UUID(), events: store.events, audit: audit, authorize: {
                guard authorized.withLock({ $0 }) else { throw ClusterEnrolledLinkError.unauthorizedPeer }
            }) {
                XCTFail("Image preparation ran after worker authorization changed")
                throw ClusterEnrolledLinkError.invalidHandshake
            }
            XCTFail("Expected authorization refusal")
        } catch {
            XCTAssertEqual(error as? ClusterEnrolledLinkError, .unauthorizedPeer)
        }
        XCTAssertFalse(try store.events.loadAll().contains { $0.type == ClusterEventKind.imagePrepared.rawValue })
    }

    func testNodeImagePullBindsTheWorkerAndWithholdsAReceiptAfterOperatorChange() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-image-link-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        let workerStore = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        try store.migrate()
        try workerStore.migrate()
        let worker = try MeasuredWorkerLink(controlStore: store)
        let subject = "test-worker-image-owner"
        let code = CodeIdentity(teamIdentifier: "TESTTEAM01", signingIdentifier: "hostwright-image-fixture",
            codeDirectoryHash: String(repeating: "a", count: 40), validationMode: .installedRequirement)
        let timestamp = ISO8601DateFormatter().string(from: Date())
        try store.controlIdentities.bootstrap(.init(subjectID: subject, userID: 501, codeIdentity: code,
            declaredBySubjectID: subject, declaredAt: timestamp, updatedAt: timestamp))
        try store.rbac.bootstrapDefaultRolesAndOwner(subjectID: subject, timestamp: timestamp)
        let actor = LocalSubject(identifier: subject, userID: 501, codeIdentityHash: code.codeDirectoryHash)
        let links = DaemonClusterControlLinks()
        let digest = "sha256:" + String(repeating: "b", count: 64)
        let reference = "registry.invalid/fixture@\(digest)"
        let options = ["image", "pull", reference, "--node", worker.workerID.uuidString.lowercased(),
                       "--runtime-provider", "apple-cli", "--output", "json"]
        XCTAssertThrowsError(try CLIControlRoute.classify(
            arguments: ["image", "pull", "registry.invalid/fixture:tag", "--node", worker.workerID.uuidString]
        ))
        let route = try CLIControlRoute.classify(arguments: options)
        XCTAssertEqual(route.operation, "cluster.image.pull")
        XCTAssertTrue(route.mutating)
        let controlTrail = TamperEvidentAuditTrail(store: store, keyStore: InMemoryAuditSigningKeyStore())
        let workerAudit = TamperEvidentAuditTrail(store: workerStore, keyStore: InMemoryAuditSigningKeyStore())
        let captured = Mutex<[ClusterWorkerImagePullRequest]>([])
        let changeOperator = Mutex(false)
        let changeOperatorAtAudit = Mutex(false)
        let controlAudit = ClusterReadAuditHook(trail: controlTrail) { event in
            if event.reasonCode == "cluster.image.pull.prepared", changeOperatorAtAudit.withLock({ $0 }) {
                try store.withValidatedConnection {
                    try $0.run("UPDATE peer_identities SET generation = 2 WHERE subject_id = ?", bindings: [.text(subject)])
                }
            }
        }
        try await worker.withSession(workerStore: workerStore, workerExchangeTimeout: .seconds(1), prepareImage: { request, handoff, requireLiveSession in
            try await DaemonClusterWorkerImagePull.prepare(request, control: worker.authority.controlNodeUUID,
                                                         events: workerStore.events, audit: workerAudit, authorize: requireLiveSession) {
                try requireLiveSession()
                try await Task.sleep(for: .milliseconds(1_250))
                try requireLiveSession()
                XCTAssertEqual(request.nodeUUID, worker.workerID)
                XCTAssertEqual(handoff.nodeID, ClusterNodeID(uuid: worker.authority.controlNodeUUID))
                XCTAssertEqual(request.reference, reference)
                XCTAssertEqual(request.platform, "linux/arm64")
                captured.withLock { $0.append(request) }
                if changeOperator.withLock({ $0 }) {
                    try store.withValidatedConnection {
                        try $0.run("UPDATE peer_identities SET generation = 2 WHERE subject_id = ?", bindings: [.text(subject)])
                    }
                }
                return try RuntimeImageDigestLock(requestedReference: reference, resolvedReference: reference, descriptorDigest: digest,
                    variantDigest: digest, operatingSystem: "linux", architecture: "arm64", providerID: .appleContainerCLI,
                    capabilitySHA256: String(repeating: "c", count: 64), nodeUUID: worker.workerID)
            }
        }) { session, _ in
            try links.register(.init(target: .init(nodeUUID: worker.workerID, address: "127.0.0.1:4431",
                    serverSHA256: session.worker.certificateSHA256), authority: worker.authority, session: session),
                repository: ClusterWorkerRemovalRepository(store: store))
            let authorization = DaemonClusterInitialUpAuthorization(
                store: store, rbac: RBACAuthorizationEngine(repository: store.rbac), admission: AdmissionPolicyEngine(repository: store.admission)
            )
            func request(_ node: UUID) -> ControlRequestEnvelope {
                let scoped = route.withAuthorizationScope(.init(projectIdentifier: nil, resourceIdentifier: node.uuidString.lowercased()))
                return .init(protocolRevision: .current, requestID: "prepare-worker-image", operation: route.operation, timeoutMilliseconds: 30_000, body: scoped.requestBody())
            }
            let authorized = request(worker.workerID)
            var environment = CLIEnvironment.live.authorizingClusterLifecycle(as: subject, caller: .init(request: authorized, actor: actor))
            _ = HostwrightDaemonControlService.configureClusterControl(role: .control, store: store, clusterKeychain: nil,
                links: links, authorization: authorization, auditRecorder: controlAudit, environment: &environment)
            let unscoped = ControlRequestEnvelope(protocolRevision: .current, requestID: "prepare-worker-image",
                operation: route.operation, timeoutMilliseconds: 30_000, body: route.requestBody())
            let prepared = try XCTUnwrap(CLIControlCommandExecutor.prepare(request: unscoped, environment: environment))
            XCTAssertEqual(prepared.route.authorizationScope.resourceIdentifier, worker.workerID.uuidString.lowercased())
            XCTAssertThrowsError(try CLIControlCommandExecutor.prepare(request: request(UUID()), environment: environment))
            XCTAssertTrue(captured.withLock { $0.isEmpty })

            let result = try CLIControlResultContract.result(
                from: CLIControlCommandExecutor.execute(prepared: prepared)
            )
            XCTAssertEqual(result.exitCode, 0, result.standardError)
            struct Receipt: Decodable {
                let nodeUUID: UUID
                let operationUUID: UUID
                let lock: RuntimeImageDigestLock
            }
            let receipt = try JSONDecoder().decode(Receipt.self, from: Data(result.standardOutput.utf8))
            XCTAssertEqual(receipt.nodeUUID, worker.workerID)
            XCTAssertEqual(receipt.operationUUID, captured.withLock { $0.first?.requestUUID })
            XCTAssertEqual(receipt.lock.nodeUUID, worker.workerID)
            XCTAssertEqual(receipt.lock.descriptorDigest, digest)

            changeOperator.withLock { $0 = true }
            let denied = try CLIControlResultContract.result(
                from: XCTUnwrap(CLIControlCommandExecutor.execute(request: authorized, environment: environment))
            )
            XCTAssertNotEqual(denied.exitCode, 0)
            XCTAssertFalse(denied.standardOutput.contains(digest))
            changeOperator.withLock { $0 = false }
            try store.withValidatedConnection {
                try $0.run("UPDATE peer_identities SET generation = 1 WHERE subject_id = ?", bindings: [.text(subject)])
            }
            changeOperatorAtAudit.withLock { $0 = true }
            let deniedAfterAudit = try CLIControlResultContract.result(
                from: XCTUnwrap(CLIControlCommandExecutor.execute(request: authorized, environment: environment))
            )
            XCTAssertNotEqual(deniedAfterAudit.exitCode, 0)
            XCTAssertFalse(deniedAfterAudit.standardOutput.contains(digest))
            let imageRequests = captured.withLock { $0 }
            XCTAssertEqual(imageRequests.count, 3)
            let eventIDs = try store.events.loadAll().filter { $0.type == ClusterEventKind.imagePrepared.rawValue }.map {
                try JSONDecoder().decode(ClusterOperationContext.self, from: Data($0.payloadJSONRedacted.utf8)).clusterOperationUUID
            }
            XCTAssertEqual(eventIDs, [receipt.operationUUID, try XCTUnwrap(imageRequests.last).requestUUID])
            let reopenedWorker = SQLiteStateStore(path: workerStore.path)
            let workerEvents = try reopenedWorker.events.loadAll().filter { $0.type == ClusterEventKind.imagePrepared.rawValue }
            let workerOperations = try workerEvents.map {
                try JSONDecoder().decode(ClusterOperationContext.self, from: Data($0.payloadJSONRedacted.utf8)).clusterOperationUUID
            }
            XCTAssertEqual(workerOperations, imageRequests.map(\.requestUUID))
            XCTAssertTrue(workerEvents.allSatisfy { !$0.payloadJSONRedacted.contains(reference) })
            let controlExport = try controlTrail.exportVerified()
            let workerExport = try workerAudit.exportVerified()
            let controllerRecords = try JSONDecoder().decode(AuditExportBundle.self, from: controlExport).records.map(\.record)
            let workerRecords = try JSONDecoder().decode(AuditExportBundle.self, from: workerExport).records.map(\.record)
            XCTAssertEqual(try TamperEvidentAuditTrail.verifyExport(controlExport).health, .healthy)
            XCTAssertEqual(try TamperEvidentAuditTrail.verifyExport(workerExport).health, .healthy)
            XCTAssertEqual(controllerRecords.map(\.outcome), ["issued", "prepared", "issued", "unconfirmed", "issued", "prepared", "unconfirmed"])
            XCTAssertEqual(workerRecords.map(\.outcome), ["accepted", "prepared", "accepted", "prepared", "accepted", "prepared"])
            XCTAssertEqual(controllerRecords.prefix(6).map(\.operationRef), workerRecords.map(\.operationRef))
            XCTAssertEqual(controllerRecords.prefix(6).map(\.payloadDigest), workerRecords.map(\.payloadDigest))

        }
    }
}
