import Foundation
import HostwrightCLI
import HostwrightCommandTransport
import HostwrightControlPlane
import HostwrightPolicy
@testable import HostwrightDaemon
@testable import HostwrightState
import XCTest

final class ClusterAutoReplacementPolicyControlTests: XCTestCase {
    func testDefaultOffAndOnlyAnActiveGlobalAdministratorCanChangePolicy() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SQLiteStateStore(path: root.appendingPathComponent("state.sqlite").path)
        try store.migrate()
        let timestamp = ISO8601DateFormatter().string(from: Date())
        func record(_ subject: String) -> ControlPeerIdentityRecord {
            let identity = CodeIdentity(teamIdentifier: "993YC3JY4Q", signingIdentifier: "hostwright-\(subject)",
                codeDirectoryHash: String(repeating: subject == "owner" ? "a" : "b", count: 40), validationMode: .installedRequirement)
            return ControlPeerIdentityRecord(subjectID: subject, userID: 501, codeIdentity: identity, declaredBySubjectID: "owner",
                                             declaredAt: timestamp, updatedAt: timestamp)
        }
        try store.controlIdentities.bootstrap(record("owner"))
        try store.rbac.bootstrapDefaultRolesAndOwner(subjectID: "owner", timestamp: timestamp)
        try store.controlIdentities.declare(record("scoped"))
        _ = try store.rbac.createBinding(RBACBindingRecord(
            bindingID: "scoped-owner", subjectID: "scoped", roleID: "owner",
            scope: .init(kind: .project, identifier: UUID().uuidString.lowercased()), createdBySubjectID: "owner",
            createdAt: timestamp, updatedAt: timestamp
        ))
        _ = try ClusterControlIdentityRepository(store: store).initialize(
            productVersion: "0.0.3", hasPersistedCredentials: { false }, recover: { _, _ in nil }
        ) { cluster, node in
            try ClusterControlCertificate(clusterUUID: cluster, nodeUUID: node, generation: 1, authorityDER: Data([1, 2, 3]))
        }
        let repository = ClusterWorkerRemovalRepository(store: store)
        let authority = try XCTUnwrap(repository.controlAuthority())
        let policy = ClusterAutoReplacementPolicy(store: store)
        let authorizer = DaemonClusterInitialUpAuthorization(
            store: store, rbac: RBACAuthorizationEngine(repository: store.rbac), admission: AdmissionPolicyEngine(repository: store.admission)
        )

        func run(_ action: String, as subject: String = "owner") throws -> CLIRunResult {
            let route = try CLIControlRoute.classify(arguments: ["cluster", "policy", "auto-replacement", action, "--json"])
            XCTAssertEqual(route.mutating, action != "status")
            XCTAssertEqual(route.operation, "cluster.policy.auto-replacement")
            XCTAssertFalse(ControlProtocolCompatibility.acceptsRequest(operation: route.operation, revision: .scheduler))
            let request = ControlRequestEnvelope(protocolRevision: .current, requestID: UUID().uuidString.lowercased(),
                operation: route.operation, timeoutMilliseconds: 5_000, body: route.requestBody())
            let actor = LocalSubject(identifier: subject, userID: 501, codeIdentityHash: record(subject).codeIdentity.codeDirectoryHash)
            var environment = CLIEnvironment.live.authorizingClusterLifecycle(as: subject, caller: .init(request: request, actor: actor))
            environment.clusterAutoReplacementPolicy = { try authorizer.autoReplacementPolicy($0, caller: $1) }
            let prepared = try XCTUnwrap(CLIControlCommandExecutor.prepare(request: request, environment: environment))
            return try CLIControlResultContract.result(from: CLIControlCommandExecutor.execute(prepared: prepared))
        }

        let status = try run("status")
        XCTAssertEqual(status.exitCode, 0, status.standardError)
        XCTAssertFalse(try XCTUnwrap(JSONSerialization.jsonObject(with: Data(status.standardOutput.utf8)) as? [String: Any])["enabled"] as? Bool ?? true)
        XCTAssertNotEqual(try run("enable", as: "scoped").exitCode, 0)
        XCTAssertFalse(try policy.enabled(authority: authority))
        let enabled = try run("enable")
        XCTAssertEqual(enabled.exitCode, 0, enabled.standardError)
        let reopened = ClusterAutoReplacementPolicy(store: SQLiteStateStore(configuration: store.configuration))
        XCTAssertTrue(try reopened.enabled(authority: authority))
        let disabled = try run("disable")
        XCTAssertEqual(disabled.exitCode, 0, disabled.standardError)
        XCTAssertFalse(try reopened.enabled(authority: authority))

        let owner = try XCTUnwrap(store.controlIdentities.loadIdentity("owner"))
        XCTAssertThrowsError(try policy.setEnabled(true, authority: authority, subject: "owner", generation: owner.generation + 1))
        try store.withValidatedConnection { connection in
            try connection.run("UPDATE cluster_identity SET recovery_hold = 1 WHERE singleton = 1")
        }
        XCTAssertThrowsError(try policy.setEnabled(true, authority: authority, subject: "owner", generation: owner.generation))
    }
}
