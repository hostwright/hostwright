import Foundation
import HostwrightCLI
import HostwrightCommandTransport
import HostwrightControlPlane
import HostwrightCore
import HostwrightPolicy
@testable import HostwrightState
import XCTest

final class ClusterSecretPolicyControlTests: XCTestCase {
    func testScopedControlRouteMutatesOnlyAuthorizedWorkerProject() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try Fixture(store: SQLiteStateStore(path: root.appendingPathComponent("state.sqlite").path))
        let project = try fixture.prepare(project: "alpha")
        XCTAssertEqual(project.route.operation, "cluster.policy.secrets")
        XCTAssertEqual(project.route.transport, .persistentControlAPI)
        XCTAssertEqual(project.route.execution, .unary)
        XCTAssertTrue(project.route.mutating)
        XCTAssertFalse(ControlProtocolCompatibility.acceptsRequest(operation: project.route.operation, revision: .scheduler))
        XCTAssertEqual(project.route.authorizationScope.projectIdentifier, fixture.alpha.uuidString.lowercased())
        XCTAssertEqual(project.route.authorizationScope.resourceIdentifier, fixture.worker.uuidString.lowercased())
        XCTAssertThrowsError(try fixture.authorizer.authorize(
            subject: fixture.subject("owner"), request: project.request, at: fixture.now
        )) { XCTAssertEqual($0 as? RBACAuthorizationError, .invalidTarget) }
        XCTAssertFalse(try fixture.policy.allowsWorker(fixture.worker, projectUUID: fixture.alpha))

        XCTAssertEqual(try fixture.decision(project, as: "project-operator").effect, .allow)
        try fixture.execute(project)
        XCTAssertTrue(try fixture.policy.allowsWorker(fixture.worker, projectUUID: fixture.alpha))
        XCTAssertFalse(try fixture.policy.allowsWorker(fixture.worker, projectUUID: fixture.beta))

        let otherProject = try fixture.prepare(project: fixture.beta.uuidString)
        XCTAssertEqual(try fixture.decision(otherProject, as: "project-operator").effect, .deny)
        XCTAssertThrowsError(try fixture.prepare(project: "absent-project")) {
            XCTAssertEqual(($0 as? HostwrightDiagnostic)?.code, .daemonDenied)
        }
        let forged = CLIControlAuthorizationScope(
            projectIdentifier: fixture.beta.uuidString.lowercased(),
            resourceIdentifier: fixture.worker.uuidString.lowercased()
        )
        XCTAssertThrowsError(try fixture.prepare(project: "alpha", declared: forged)) {
            XCTAssertEqual(($0 as? HostwrightDiagnostic)?.code, .controlAPIInvalid)
        }

        let global = try fixture.prepare(project: nil)
        XCTAssertNil(global.route.authorizationScope.projectIdentifier)
        XCTAssertEqual(global.route.authorizationScope.resourceIdentifier, fixture.worker.uuidString.lowercased())
        for scoped in ["project-operator", "node-operator", "node-rule-operator", "node-delegate"] {
            XCTAssertEqual(try fixture.decision(project, as: scoped).effect, .allow)
            XCTAssertEqual(try fixture.decision(global, as: scoped).effect, .deny)
        }
        XCTAssertEqual(try fixture.decision(global, as: "global-delegate").effect, .allow)
        XCTAssertEqual(try fixture.decision(global, as: "owner").effect, .allow)
        try fixture.execute(global)
        XCTAssertTrue(try fixture.policy.allowsWorker(fixture.worker, projectUUID: fixture.beta))

        let deny = try fixture.prepare(project: "alpha", allowed: false)
        XCTAssertEqual(try fixture.decision(deny, as: "project-operator").effect, .allow)
        try fixture.execute(deny)
        XCTAssertFalse(try fixture.policy.allowsWorker(fixture.worker, projectUUID: fixture.alpha))
        XCTAssertTrue(try fixture.policy.allowsWorker(fixture.worker, projectUUID: fixture.beta))
        try fixture.denyOwnerForNode()
        XCTAssertEqual(try fixture.decision(global, as: "owner").reasonCode, "authorization.explicit-deny")
    }

    private struct Fixture {
        let store: SQLiteStateStore
        let worker = UUID()
        let alpha = UUID()
        let beta = UUID()
        let now = Date()
        let stamp = "2026-08-02T20:00:00Z"
        let authorizer: RBACAuthorizationEngine
        let subjects = [
            "owner": "a", "project-operator": "b", "node-operator": "c", "node-rule-operator": "d",
            "node-delegate": "e", "global-delegate": "f"
        ]

        var policy: ClusterSecretPolicyRepository { ClusterSecretPolicyRepository(store: store) }
        var nodeScope: RBACScope { .init(kind: .resource, identifier: worker.uuidString.lowercased()) }

        init(store: SQLiteStateStore) throws {
            self.store = store
            authorizer = RBACAuthorizationEngine(repository: store.rbac)
            try store.migrate()
            _ = try ClusterControlIdentityRepository(store: store).initialize(
                productVersion: "0.0.3", hasPersistedCredentials: { false }, recover: { _, _ in nil }
            ) { cluster, node in
                try ClusterControlCertificate(clusterUUID: cluster, nodeUUID: node, generation: 1, authorityDER: Data([1, 2, 3]))
            }
            let expiry = try XCTUnwrap(ClusterNodeRepository.milliseconds(now.addingTimeInterval(600)))
            try store.withValidatedConnection { connection in
                try connection.transaction {
                    try connection.run("""
                        INSERT INTO cluster_nodes (node_uuid, name, address, condition, versions_json, certificate_generation,
                            leaf_expires_at_ms, server_certificate_sha256, client_certificate_sha256)
                        VALUES (?, 'policy-worker', '192.0.2.10:8443', 'Ready', '{}', 1, ?, ?, ?)
                        """, bindings: [
                            .text(worker.uuidString.lowercased()), .int64(expiry),
                            .text(String(repeating: "a", count: 64)), .text(String(repeating: "b", count: 64))
                        ])
                    for (name, id) in [("alpha", alpha), ("beta", beta)] {
                        try connection.run("""
                            INSERT INTO projects (id, name, resource_uuid, manifest_hash, created_at, updated_at)
                            VALUES (?, ?, ?, ?, ?, ?)
                            """, bindings: [
                                .text("project-\(name)"), .text(name), .text(id.uuidString.lowercased()),
                                .text(String(repeating: "c", count: 64)), .text(stamp), .text(stamp)
                            ])
                    }
                }
            }
            try store.controlIdentities.bootstrap(identity("owner"))
            try store.rbac.bootstrapDefaultRolesAndOwner(subjectID: "owner", timestamp: stamp)
            for id in subjects.keys.sorted() where id != "owner" { try store.controlIdentities.declare(identity(id)) }
            let global = RBACScope(kind: .global)
            let project = RBACScope(kind: .project, identifier: alpha.uuidString.lowercased())
            try createRole("cluster-secret-policy", effect: .allow, scope: global)
            try bind("project-operator", role: "cluster-secret-policy", scope: project)
            try bind("node-operator", role: "cluster-secret-policy", scope: nodeScope)
            try createRole("worker-secret-policy", effect: .allow, scope: nodeScope)
            try bind("node-rule-operator", role: "worker-secret-policy", scope: global)
            try delegate("node-delegate", outer: nodeScope, rule: global)
            try delegate("global-delegate", outer: global, rule: global)
        }

        func subject(_ id: String) -> LocalSubject {
            LocalSubject(identifier: id, userID: 501, codeIdentityHash: String(repeating: subjects[id] ?? "0", count: 40))
        }

        func decision(_ prepared: CLIControlPreparedCommand, as id: String) throws -> RBACDecision {
            let scope = prepared.route.authorizationScope
            return try authorizer.authorize(
                subject: subject(id), request: prepared.request, authoritativeProjectIdentifier: scope.projectIdentifier,
                authoritativeResourceIdentifier: scope.resourceIdentifier, at: now
            )
        }

        func prepare(project: String?, allowed: Bool = true, declared: CLIControlAuthorizationScope? = nil) throws -> CLIControlPreparedCommand {
            var arguments = ["cluster", "policy", "secrets", allowed ? "allow" : "deny", "--node", "policy-worker"]
            if let project { arguments += ["--project", project] }
            arguments.append("--json")
            var route = try CLIControlRoute.classify(arguments: arguments)
            if let declared { route = route.withAuthorizationScope(declared) }
            let id = UUID().uuidString.lowercased()
            let request = ControlRequestEnvelope(
                protocolRevision: .current, requestID: id, operation: route.operation, timeoutMilliseconds: 5_000,
                idempotencyKey: id, body: route.requestBody()
            )
            var environment = CLIEnvironment.live
            environment.clusterNodeRoster = ClusterNodeRepository(store: store)
            let prepared = try CLIControlCommandExecutor.prepare(request: request, environment: environment)
            return try XCTUnwrap(prepared)
        }

        func execute(_ prepared: CLIControlPreparedCommand) throws {
            let response = try CLIControlCommandExecutor.execute(prepared: prepared)
            let result = try CLIControlResultContract.result(from: response)
            XCTAssertEqual(result.exitCode, 0, result.standardError)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.standardOutput.utf8)) as? [String: Any])
            XCTAssertEqual(json["nodeUUID"] as? String, worker.uuidString.lowercased())
            XCTAssertEqual(json["projectUUID"] as? String, prepared.route.authorizationScope.projectIdentifier)
            XCTAssertEqual(json["allowed"] as? Bool, prepared.route.subcommand == "allow")
        }

        func denyOwnerForNode() throws {
            try createRole("deny-worker-secret-policy", effect: .deny, scope: nodeScope)
            try bind("owner", role: "deny-worker-secret-policy", scope: nodeScope)
        }

        private func identity(_ id: String) -> ControlPeerIdentityRecord {
            ControlPeerIdentityRecord(
                subjectID: id, userID: 501,
                codeIdentity: CodeIdentity(
                    teamIdentifier: "993YC3JY4Q", signingIdentifier: "hostwright-\(id)",
                    codeDirectoryHash: subject(id).codeIdentityHash, validationMode: .installedRequirement
                ), declaredBySubjectID: "owner", declaredAt: stamp, updatedAt: stamp
            )
        }

        private func createRole(_ id: String, effect: RBACEffect, scope: RBACScope) throws {
            _ = try store.rbac.createCustomRole(
                RBACRoleRecord(
                    roleID: id, builtIn: false,
                    rules: [RBACRule(identifier: "\(id)-rule", effect: effect, resources: [.clusterPolicy], verbs: [.update], scope: scope)],
                    createdBySubjectID: "owner", createdAt: stamp, updatedAt: stamp
                ), actorSubjectID: "owner", timestamp: stamp
            )
        }

        private func bind(_ subject: String, role: String, scope: RBACScope) throws {
            _ = try store.rbac.createBinding(RBACBindingRecord(
                bindingID: "\(subject)-\(role)", subjectID: subject, roleID: role, scope: scope,
                createdBySubjectID: "owner", createdAt: stamp, updatedAt: stamp
            ))
        }

        private func delegate(_ subject: String, outer: RBACScope, rule: RBACScope) throws {
            _ = try store.rbac.createDelegation(RBACDelegationRecord(
                delegationID: subject, delegatorSubjectID: "owner", delegateSubjectID: subject,
                roleIDs: ["cluster-secret-policy"], delegatedRules: [
                    RBACRule(identifier: "\(subject)-rule", effect: .allow, resources: [.clusterPolicy], verbs: [.update], scope: rule)
                ], scope: outer, expiresAt: ISO8601DateFormatter().string(from: now.addingTimeInterval(600)),
                createdAt: stamp, updatedAt: stamp
            ))
        }
    }
}
