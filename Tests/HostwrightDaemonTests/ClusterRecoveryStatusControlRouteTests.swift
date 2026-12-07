import Foundation
import HostwrightCLI
import HostwrightCommandTransport
import HostwrightControlPlane
import HostwrightCore
import XCTest

@testable import HostwrightDaemon
@testable import HostwrightPolicy
@testable import HostwrightState

final class ClusterRecoveryStatusControlRouteTests: XCTestCase {
    func testRecoveryStatusUsesOnlyTheExistingClusterReadPermission() throws {
        let route = try CLIControlRoute.classify(arguments: ["cluster", "recover", "status", "--json"])
        XCTAssertEqual(route.transport, .persistentControlAPI)
        XCTAssertEqual(route.execution, .unary)
        XCTAssertEqual(route.operation, "cluster.recovery")
        XCTAssertEqual(route.subcommand, "status")
        XCTAssertEqual(route.output, .json)
        XCTAssertEqual(ControlProtocolCompatibility.requiredRevision(for: route.operation), .current)
        let request = ControlRequestEnvelope(
            protocolRevision: .current, requestID: "cluster-recovery-status", operation: route.operation,
            body: route.requestBody()
        )
        XCTAssertEqual(try CLIControlRoute.validate(request: request), route)
        XCTAssertFalse(try DaemonControlOperationClassification.isMutation(request))
        let authorization = try RBACAuthorizationEngine.target(for: request)
        XCTAssertEqual(authorization.resource, .cluster)
        XCTAssertEqual(authorization.verb, .get)
        XCTAssertNil(authorization.projectIdentifier)
        XCTAssertNil(authorization.resourceIdentifier)
    }

    func testRecoveryStatusReadsTheRestoredStoreOnlyInAnAuthenticatedControlContext() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hostwright-recovery-command-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SQLiteStateStore(path: directory.appendingPathComponent("state.sqlite").path)
        try store.migrate()
        _ = try ClusterControlIdentityRepository(store: store).initialize(
            productVersion: "0.0.3", hasPersistedCredentials: { false }, recover: { _, _ in nil }
        ) { cluster, node in
            try ClusterControlCertificate(clusterUUID: cluster, nodeUUID: node, generation: 1, authorityDER: Data([1]))
        }
        try store.withValidatedConnection { connection in
            try connection.transaction { try ClusterRestoreSafety.apply(to: connection) }
        }
        var environment = CLIEnvironment(
            fileExists: { _ in false }, readTextFile: { _ in
                throw HostwrightDiagnostic(code: .unsafeExposure, message: "Unexpected manifest read.")
            },
            writeTextFile: { _, _ in XCTFail("Recovery status must not write files.") },
            executablePath: { _ in nil }, swiftVersion: { nil },
            platformSnapshot: { .current }, operatingSystemDescription: { "Test host" }
        )
        let arguments = ["cluster", "recover", "status", "--json"]
        environment.clusterRecoveryStatus = ClusterRestoreRecoveryStatusRepository(store: store)
        let unauthenticated = HostwrightCLI.run(arguments: arguments, environment: environment)
        XCTAssertNotEqual(unauthenticated.exitCode, 0)
        XCTAssertTrue(unauthenticated.standardError.contains("authenticated control daemon"))

        environment.lifecycleScheduler = LifecycleSchedulerContext(subjectID: "recovery-reader", refresh: {
            throw HostwrightDiagnostic(code: .unsafeExposure, message: "Unexpected scheduler read.")
        })
        let route = try CLIControlRoute.classify(arguments: arguments)
        let request = ControlRequestEnvelope(
            protocolRevision: .current, requestID: "cluster-recovery-status-execution", operation: route.operation,
            body: route.requestBody()
        )
        let prepared = try XCTUnwrap(CLIControlCommandExecutor.prepare(request: request, environment: environment))
        let response = try CLIControlCommandExecutor.execute(prepared: prepared)
        XCTAssertEqual(response.status, .completed)
        let result = try CLIControlResultContract.result(from: response)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.standardOutput.utf8)) as? [String: Any])
        XCTAssertEqual(body["kind"] as? String, "cluster.recover.status")
        XCTAssertEqual(body["held"] as? Bool, true)
        XCTAssertNotNil((body["recoveryUUID"] as? String).flatMap(UUID.init(uuidString:)))
        XCTAssertEqual(body["inventoriedNodes"] as? [String], [])
        XCTAssertEqual(body["unresolvedNodes"] as? [String], [])

        environment.clusterRecoveryStatus = nil
        let notControl = HostwrightCLI.run(arguments: arguments, environment: environment)
        XCTAssertNotEqual(notControl.exitCode, 0)
        XCTAssertTrue(notControl.standardError.contains("authenticated control daemon"))
    }

    func testRecoveryStatusRejectsMutationAndStateOverrides() throws {
        for suffix in [
            ["release"], ["status", "--recovery", "example"], ["status", "--offline", "worker"],
            ["status", "--state-db", "foreign.sqlite"], ["status", "--json", "--output", "text"]
        ] {
            XCTAssertThrowsError(try CLIControlRoute.classify(arguments: ["cluster", "recover"] + suffix))
        }
        let explicit = try CLIControlRoute.classify(arguments: ["cluster", "recover", "status", "--output", "json"])
        XCTAssertEqual(explicit.output, .json)
    }

    func testRecoveryChangesRequireClusterAdminAndExactConfirmation() throws {
        let recovery = UUID().uuidString.lowercased(), worker = UUID().uuidString.lowercased()
        let commands = [
            ["cluster", "recover", "release", "--confirm-recovery", recovery, "--acknowledge-offline", worker],
            ["cluster", "recover", "reauthorize", "--recovery", recovery, "--node", worker],
        ]
        for arguments in commands {
            let route = try CLIControlRoute.classify(arguments: arguments)
            let id = UUID().uuidString.lowercased()
            let request = ControlRequestEnvelope(protocolRevision: .current, requestID: id, operation: route.operation,
                                                 idempotencyKey: id, body: route.requestBody())
            XCTAssertEqual(try CLIControlRoute.validate(request: request), route)
            XCTAssertTrue(try DaemonControlOperationClassification.isMutation(request))
            let target = try RBACAuthorizationEngine.target(for: request)
            XCTAssertEqual(target.resource, .cluster)
            XCTAssertEqual(target.verb, .admin)
            XCTAssertNil(target.projectIdentifier)
            XCTAssertNil(target.resourceIdentifier)
        }
        XCTAssertThrowsError(try CLIControlRoute.classify(arguments: commands[0] + ["--acknowledge-offline", worker]))
    }

    func testAuthorizedRecoveryReleaseUsesOnlyTheDaemonStateStore() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hostwright-recovery-release-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SQLiteStateStore(path: directory.appendingPathComponent("state.sqlite").path)
        try store.migrate()
        _ = try ClusterControlIdentityRepository(store: store).initialize(
            productVersion: HostwrightIdentity.version, hasPersistedCredentials: { false }, recover: { _, _ in nil }
        ) { cluster, node in
            try ClusterControlCertificate(clusterUUID: cluster, nodeUUID: node, generation: 1, authorityDER: Data([1]))
        }
        try store.withValidatedConnection { connection in
            try connection.transaction { try ClusterRestoreSafety.apply(to: connection) }
        }
        let status = ClusterRestoreRecoveryStatusRepository(store: store)
        let recovery = try XCTUnwrap(status.status()?.recoveryUUID)
        let command = ["cluster", "recover", "release", "--confirm-recovery", recovery]
        let route = try CLIControlRoute.classify(arguments: command)
        let id = UUID().uuidString.lowercased()
        let request = ControlRequestEnvelope(protocolRevision: .current, requestID: id, operation: route.operation,
                                             idempotencyKey: id, body: route.requestBody())
        var environment = CLIEnvironment.live
        let resolution = try HostwrightLocalPathResolver.resolve(explicitStateDatabasePath: store.path,
                                                                 homeDirectory: directory.path, environment: [:])
        environment.localPathResolution = { _ in resolution }
        let repository = ClusterRestoreReleaseRepository(store: store)
        environment.clusterRecoveryChange = { change in
            guard case .release(let recovery, let offline) = change else { throw ClusterRestoreReleaseError.recoveryUnavailable }
            return try repository.release(proof: repository.authority(recovery: recovery), acknowledgeOffline: offline)
        }
        let direct = HostwrightCLI.run(arguments: command, environment: environment)
        XCTAssertNotEqual(direct.exitCode, 0)
        XCTAssertEqual(try status.status()?.held, true)

        let prepared = try XCTUnwrap(CLIControlCommandExecutor.prepare(request: request, environment: environment))
        let response = try CLIControlCommandExecutor.execute(prepared: prepared)
        let result = try CLIControlResultContract.result(from: response)
        XCTAssertEqual(result.exitCode, 0, result.standardError)
        XCTAssertEqual(try status.status()?.held, false)
    }

    func testReleaseRequiresCompleteInventoryAndLeavesOfflineWorkersFenced() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hostwright-recovery-fence-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SQLiteStateStore(path: directory.appendingPathComponent("state.sqlite").path)
        try store.migrate()
        _ = try ClusterControlIdentityRepository(store: store).initialize(
            productVersion: HostwrightIdentity.version, hasPersistedCredentials: { false }, recover: { _, _ in nil }
        ) { cluster, node in
            try ClusterControlCertificate(clusterUUID: cluster, nodeUUID: node, generation: 1, authorityDER: Data([1]))
        }
        let ahead = UUID(), offline = UUID()
        let pin = String(repeating: "a", count: 64)
        let key: (UUID) -> String = { $0.uuidString.lowercased() }
        let expiry = Int64(Date().addingTimeInterval(300).timeIntervalSince1970 * 1_000)
        try store.withValidatedConnection { connection in
            for (node, name) in [(ahead, "ahead"), (offline, "offline")] {
                try connection.run("""
                    INSERT INTO cluster_nodes (node_uuid, name, role, condition, versions_json, address,
                        certificate_generation, leaf_expires_at_ms, server_certificate_sha256, client_certificate_sha256)
                    VALUES (?, ?, 'worker', 'Unknown', '{}', '127.0.0.1:8443', 1, ?, ?, ?)
                    """, bindings: [.text(key(node)), .text(name), .int64(expiry), .text(pin),
                                     .text(String(repeating: "b", count: 64))])
            }
            try connection.transaction { try ClusterRestoreSafety.apply(to: connection) }
        }
        let status = ClusterRestoreRecoveryStatusRepository(store: store)
        let recovery = try XCTUnwrap(UUID(uuidString: XCTUnwrap(status.status()?.recoveryUUID)))
        let release = ClusterRestoreReleaseRepository(store: store)
        let proof = try release.authority(recovery: recovery)
        try store.withValidatedConnection {
            try $0.run("INSERT INTO cluster_recovery_worker_receipts VALUES (?, ?, 9, ?, ?)",
                       bindings: [.text(key(ahead)), .text(key(recovery)), .text(key(UUID())), .text(pin)])
        }
        XCTAssertEqual(try status.status()?.partialInventoryNodes, [key(ahead)])
        XCTAssertEqual(try status.status()?.unresolvedNodes, [key(offline)])
        XCTAssertThrowsError(try release.release(proof: proof, acknowledgeOffline: [offline])) {
            XCTAssertEqual($0 as? ClusterRestoreReleaseError, .incompleteInventory)
        }
        try store.withValidatedConnection {
            try $0.run("UPDATE cluster_recovery_worker_receipts SET next_project_uuid = NULL WHERE node_uuid = ?",
                       bindings: [.text(key(ahead))])
        }
        XCTAssertThrowsError(try release.release(proof: proof, acknowledgeOffline: []))
        XCTAssertEqual(try release.release(proof: proof, acknowledgeOffline: [offline]), 10)
        XCTAssertEqual(try status.status()?.reauthorizationPendingNodes, [key(ahead), key(offline)].sorted())
        XCTAssertThrowsError(try release.reauthorize(node: offline, expectedServerSHA256: pin, proof: proof)) {
            XCTAssertEqual($0 as? ClusterRestoreReleaseError, .unavailableWorker)
        }
        XCTAssertEqual(try release.reauthorize(node: ahead, expectedServerSHA256: pin, proof: proof), 11)
        XCTAssertEqual(try status.status()?.reauthorizationPendingNodes, [key(offline)])
    }
}
