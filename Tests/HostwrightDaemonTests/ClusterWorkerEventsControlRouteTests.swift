import Foundation
import HostwrightCLI
import HostwrightCommandTransport
import HostwrightControlPlane
import HostwrightCore
import HostwrightDaemonCore
import HostwrightObservability
import XCTest

@testable import HostwrightDaemon
@testable import HostwrightPolicy
@testable import HostwrightState

final class ClusterWorkerEventsControlRouteTests: XCTestCase {
    func testWorkerEventsRequireTheExactReadOnlyControlRoute() throws {
        let worker = UUID().uuidString.lowercased()
        let arguments = ["cluster", "events", "--node", worker, "--output", "json"]
        let environment = CLIEnvironment.live
        let scope = try CLIControlAuthorizationScopeResolver.resolve(
            command: CLICommand.parse(arguments: arguments), arguments: arguments, environment: environment
        )
        let route = try CLIControlRoute.classify(arguments: arguments).withAuthorizationScope(scope)
        XCTAssertEqual(scope, CLIControlAuthorizationScope(projectIdentifier: nil, resourceIdentifier: worker))
        XCTAssertEqual(route.transport, .persistentControlAPI)
        XCTAssertEqual(route.execution, .unary)
        XCTAssertEqual(route.output, .json)
        XCTAssertEqual(route.operation, "cluster.events.worker")
        XCTAssertEqual(ControlProtocolCompatibility.requiredRevision(for: route.operation), .current)
        let request = ControlRequestEnvelope(
            protocolRevision: .current, requestID: "worker-events", operation: route.operation, body: route.requestBody()
        )
        XCTAssertEqual(try CLIControlRoute.validate(request: request), route)
        XCTAssertFalse(try DaemonControlOperationClassification.isMutation(request))
        let target = try RBACAuthorizationEngine.target(for: request)
        XCTAssertEqual(target.resource, .observability)
        XCTAssertEqual(target.verb, .list)
        XCTAssertNil(target.projectIdentifier)
        XCTAssertEqual(target.resourceIdentifier, worker)

        for invalidScope in [
            CLIControlAuthorizationScope(projectIdentifier: nil, resourceIdentifier: nil),
            CLIControlAuthorizationScope(projectIdentifier: nil, resourceIdentifier: UUID().uuidString.lowercased())
        ] {
            let invalid = ControlRequestEnvelope(
                protocolRevision: .current, requestID: "invalid-worker-events", operation: route.operation,
                body: route.withAuthorizationScope(invalidScope).requestBody()
            )
            XCTAssertThrowsError(try CLIControlCommandExecutor.prepare(request: invalid, environment: environment))
        }
        for suffix in [
            ["--watch"], ["--node", worker], ["--state-db", "foreign.sqlite"], ["--project", "foreign"], ["--limit", "65"]
        ] {
            XCTAssertThrowsError(try CLIControlRoute.classify(arguments: arguments + suffix))
        }
        XCTAssertThrowsError(try CLIControlRoute.classify(arguments: ["events", "--node", worker]))
        XCTAssertEqual(try CLIControlRoute.classify(arguments: ["cluster", "events"]).operation, "events")
        XCTAssertEqual(try CLIControlRoute.classify(arguments: ["cluster", "events", "--type", "--node"]).operation, "events")
    }

    func testWorkerEventsReadOnlyTheDaemonRepositoryAndFailClosedWithoutIt() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hostwright-worker-events-route-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SQLiteStateStore(path: directory.appendingPathComponent("state.sqlite").path)
        try store.migrate()
        _ = try ClusterControlIdentityRepository(store: store).initialize(
            productVersion: HostwrightIdentity.version, hasPersistedCredentials: { false }, recover: { _, _ in nil }
        ) { cluster, node in
            try ClusterControlCertificate(clusterUUID: cluster, nodeUUID: node, generation: 1, authorityDER: Data([1]))
        }
        let workerID = UUID()
        let worker = workerID.uuidString.lowercased()
        let leaf = String(repeating: "a", count: 64)
        let expiresAt = Int64(Date().addingTimeInterval(600).timeIntervalSince1970 * 1_000)
        try store.withValidatedConnection { connection in
            try connection.run("""
                INSERT INTO cluster_nodes (node_uuid, name, role, address, versions_json, condition, certificate_generation,
                    server_certificate_sha256, client_certificate_sha256, leaf_expires_at_ms)
                VALUES (?, 'offline-worker', 'worker', '192.0.2.10:4431', '{}', 'Unknown', 1, ?, ?, ?)
                """, bindings: [.text(worker), .text(leaf), .text(String(repeating: "b", count: 64)), .int64(expiresAt)])
        }
        let authority = try XCTUnwrap(ClusterWorkerRemovalRepository(store: store).controlAuthority())
        let repository = ClusterRemoteEventRepository(store: store)
        let event = try EventLedger.clusterRecord(.assignmentAccepted, operation: ClusterOperationContext(), nodeUUID: workerID)
        let record = try ClusterRemoteEvent(HostwrightEventStreamRecord(position: 1, event: event))
        try repository.receive(.init(
            nodeUUID: workerID, requestedCursor: nil, nextCursor: record.cursor, retentionGap: false, moreAvailable: false, events: [record]
        ), node: workerID, authority: authority, serverSHA256: leaf)
        var environment = CLIEnvironment(
            fileExists: { _ in false }, readTextFile: { _ in
                throw HostwrightDiagnostic(code: .unsafeExposure, message: "Unexpected file read.")
            },
            writeTextFile: { _, _ in XCTFail("Worker events must not write files.") },
            executablePath: { _ in nil }, swiftVersion: { nil },
            platformSnapshot: { .current }, operatingSystemDescription: { "Test host" }
        )
        let links = DaemonClusterControlLinks()
        let authorization = DaemonClusterInitialUpAuthorization(
            store: store, rbac: RBACAuthorizationEngine(repository: store.rbac),
            admission: AdmissionPolicyEngine(repository: store.admission)
        )
        _ = HostwrightDaemonControlService.configureClusterControl(role: .control, store: store, clusterKeychain: nil, links: links,
                                                                authorization: authorization, environment: &environment)
        environment.localPathResolution = { _ in
            XCTFail("Worker events must use the injected daemon repository.")
            throw HostwrightDiagnostic(code: .unsafeExposure, message: "Unexpected caller path resolution.")
        }
        let arguments = ["cluster", "events", "--node", worker, "--output", "json"]
        XCTAssertNotEqual(HostwrightCLI.run(arguments: arguments, environment: environment).exitCode, 0)
        let route = try CLIControlRoute.classify(arguments: arguments).withAuthorizationScope(
            CLIControlAuthorizationScope(projectIdentifier: nil, resourceIdentifier: worker)
        )
        let request = ControlRequestEnvelope(
            protocolRevision: .current, requestID: UUID().uuidString.lowercased(), operation: route.operation,
            timeoutMilliseconds: ControlPlaneContract.maximumUnaryDeadlineMilliseconds, body: route.requestBody()
        )
        let stamp = ISO8601DateFormatter().string(from: Date())
        let hash = String(repeating: "a", count: 40)
        let actor = LocalSubject(identifier: "operator", userID: 501, codeIdentityHash: hash)
        try store.controlIdentities.bootstrap(.init(subjectID: actor.identifier, userID: actor.userID,
            codeIdentity: .init(teamIdentifier: "TESTTEAM01", signingIdentifier: "hostwright-events-fixture",
                                codeDirectoryHash: hash, validationMode: .installedRequirement),
            declaredBySubjectID: actor.identifier, declaredAt: stamp, updatedAt: stamp))
        try store.rbac.bootstrapDefaultRolesAndOwner(subjectID: actor.identifier, timestamp: stamp)
        let caller = ClusterLifecycleCaller(request: request, actor: actor)
        environment = environment.authorizingClusterLifecycle(as: actor.identifier, caller: caller)
        let response = try XCTUnwrap(CLIControlCommandExecutor.execute(request: request, environment: environment))
        let result = try CLIControlResultContract.result(from: response)
        XCTAssertEqual(response.status, .completed, "\(response.error?.message ?? "") \(result.standardError) \(result.standardOutput)")
        guard response.status == .completed else { return }
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.standardOutput.utf8)) as? [String: Any])
        XCTAssertEqual(object["nodeUUID"] as? String, worker)
        XCTAssertEqual(object["kind"] as? String, "cluster.events")
        XCTAssertEqual((object["events"] as? [[String: Any]])?.count, 1)
        XCTAssertEqual(object["nextCursor"] as? String, record.cursor)
        XCTAssertNil(object["stateDatabasePath"])
        for role in [DaemonRole.worker, .standalone] {
            _ = HostwrightDaemonControlService.configureClusterControl(role: role, store: store, clusterKeychain: nil, links: links,
                                                                    authorization: authorization, environment: &environment)
            let response = try XCTUnwrap(CLIControlCommandExecutor.execute(request: request, environment: environment))
            XCTAssertEqual(response.status, .error)
        }
    }
}
