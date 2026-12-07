import Foundation
import HostwrightCLI
import HostwrightCommandTransport
import HostwrightControlPlane
import HostwrightCore
import HostwrightObservability
import HostwrightScheduler
@testable import HostwrightState
import XCTest

final class ClusterNodeMetadataIntegrationTests: XCTestCase {
    func testControlRouteSetsAndRemovesExactNodeMetadata() throws {
        try withFixture { fixture in
            let label = ["node", "label", "build-worker", "set", "pool", "build", "--json"]
            let route = try CLIControlRoute.classify(arguments: label)
            XCTAssertEqual(route.transport, .persistentControlAPI)
            XCTAssertEqual(route.execution, .unary)
            XCTAssertTrue(route.mutating)
            XCTAssertEqual(route.operation, "node.label")
            XCTAssertFalse(ControlProtocolCompatibility.acceptsRequest(operation: route.operation, revision: .scheduler))
            XCTAssertTrue(ControlProtocolCompatibility.acceptsRequest(operation: route.operation, revision: .current))
            let bound = try XCTUnwrap(CLIControlCommandExecutor.prepare(request: Self.request(route), environment: fixture.environment))
            XCTAssertEqual(bound.route.authorizationScope.resourceIdentifier, fixture.worker.uuidString.lowercased())
            XCTAssertEqual(try result(CLIControlCommandExecutor.execute(prepared: bound)).exitCode, 0)

            for arguments in [
                ["node", "label", fixture.worker.uuidString, "set", "pool", "build-v2"],
                ["node", "taint", "build-worker", "set", "dedicated", "no-schedule", "--value", "build"],
                ["node", "taint", "build-worker", "set", "dedicated", "no-execute"],
                ["node", "taint", "build-worker", "set", "dedicated", "no-schedule", "--value", "compile"],
            ] {
                XCTAssertEqual(try result(fixture.run(arguments)).exitCode, 0)
            }
            let show = try result(fixture.run(["node", "show", "build-worker", "--json"]))
            let output = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(show.standardOutput.utf8)) as? [String: Any])
            let node = try XCTUnwrap(output["node"] as? [String: Any])
            XCTAssertEqual(node["labels"] as? [String: String], ["hostwright.io/architecture": "arm64", "pool": "build-v2"])
            XCTAssertEqual(node["taints"] as? [[String: String]], [
                ["key": "dedicated", "effect": "no-execute"],
                ["key": "dedicated", "value": "compile", "effect": "no-schedule"]
            ])
            let text = try result(fixture.run(["node", "show", "build-worker"])).standardOutput
            XCTAssertTrue(text.contains("pool=build-v2"))
            XCTAssertTrue(text.contains("dedicated=compile:no-schedule"))

            for _ in 0..<2 {
                XCTAssertEqual(try result(fixture.run(["node", "label", "build-worker", "remove", "pool"])).exitCode, 0)
                XCTAssertEqual(try result(fixture.run(["node", "taint", "build-worker", "remove", "dedicated", "no-execute"])).exitCode, 0)
            }
            let retained = try XCTUnwrap(fixture.roster.load(nameOrUUID: "build-worker"))
            XCTAssertEqual(retained.labels, ["hostwright.io/architecture": "arm64"])
            XCTAssertEqual(retained.taints?.map(\.effect), [.noSchedule])
            XCTAssertEqual(try fixture.roster.load(nameOrUUID: "neighbor")?.labels, [:])
            XCTAssertEqual(try fixture.roster.load(nameOrUUID: "neighbor")?.taints, [])
            let changes = try fixture.store.events.loadAll().filter { $0.type == ClusterEventKind.nodeMetadataChanged.rawValue }
            XCTAssertEqual(changes.count, 7)
            let payloads = try changes.map { try XCTUnwrap(ClusterEventPayload.decode($0)) }
            XCTAssertEqual(Set(payloads.map(\.nodeUUID)), [fixture.worker])
            XCTAssertEqual(Set(payloads.map(\.clusterOperationUUID)).count, 7)
            XCTAssertFalse(changes.contains { $0.payloadJSONRedacted.contains("compile") || $0.payloadJSONRedacted.contains("pool") })
        }
    }

    func testRejectsReservedMetadataForgedScopesAndReboundNames() throws {
        try withFixture { fixture in
            let arguments = ["node", "label", "build-worker", "set", "pool", "build"]
            let route = try CLIControlRoute.classify(arguments: arguments)
            let forged = route.withAuthorizationScope(.init(projectIdentifier: nil, resourceIdentifier: fixture.neighbor.uuidString.lowercased()))
            XCTAssertThrowsError(try CLIControlCommandExecutor.prepare(request: Self.request(forged), environment: fixture.environment)) {
                XCTAssertEqual(($0 as? HostwrightDiagnostic)?.code, .controlAPIInvalid)
            }
            for reserved in [
                ["node", "label", "build-worker", "set", "hostwright.io/architecture", "x86"],
                ["node", "label", "build-worker", "remove", "hostwright.io/architecture"],
                ["node", "taint", "build-worker", "set", "HOSTWRIGHT.IO/reserved", "no-schedule"],
                ["node", "taint", "build-worker", "remove", "hostwright.io/reserved", "no-schedule"],
            ] {
                let rejected = try result(fixture.run(reserved))
                XCTAssertNotEqual(rejected.exitCode, 0)
                XCTAssertTrue(rejected.standardError.contains("hostwright.io/"))
            }
            XCTAssertEqual(try fixture.roster.load(nameOrUUID: "build-worker")?.labels, ["hostwright.io/architecture": "arm64"])
            XCTAssertEqual(try fixture.roster.load(nameOrUUID: "build-worker")?.taints, [])
            XCTAssertThrowsError(try fixture.roster.metadata.apply(.label(key: "hostwright.io/architecture", value: "x86"), to: fixture.worker))

            let bound = try XCTUnwrap(CLIControlCommandExecutor.prepare(request: Self.request(route), environment: fixture.environment))
            try fixture.change("UPDATE cluster_nodes SET name = 'old-worker' WHERE name = 'build-worker'")
            try fixture.change("UPDATE cluster_nodes SET name = 'build-worker' WHERE name = 'neighbor'")
            XCTAssertThrowsError(try CLIControlCommandExecutor.execute(prepared: bound)) {
                XCTAssertEqual(($0 as? HostwrightDiagnostic)?.code, .controlAPIInvalid)
            }
            XCTAssertEqual(try fixture.roster.load(nameOrUUID: "build-worker")?.labels, [:])
            try fixture.change("UPDATE cluster_nodes SET revoked_at_ms = 1 WHERE name = 'build-worker'")
            XCTAssertNil(try fixture.roster.metadata.target(nameOrUUID: "build-worker"))
            XCTAssertThrowsError(try fixture.roster.metadata.apply(.label(key: "pool", value: "build"), to: fixture.neighbor))
            XCTAssertNotEqual(try result(fixture.run(arguments)).exitCode, 0)
            XCTAssertNotEqual(try result(Self.run(arguments, environment: .live)).exitCode, 0)
        }
    }

    func testMetadataRequiresCurrentCertificateGenerationAndActiveControl() throws {
        try withFixture { fixture in
            let metadata = fixture.roster.metadata
            let change = ClusterNodeMetadataChange.label(key: "pool", value: "build")
            XCTAssertEqual(try metadata.target(nameOrUUID: "build-worker"), fixture.worker)

            try fixture.change("UPDATE cluster_nodes SET certificate_generation = 2 WHERE name = 'build-worker'")
            XCTAssertNil(try metadata.target(nameOrUUID: "build-worker"))
            XCTAssertThrowsError(try metadata.apply(change, to: fixture.worker)) {
                XCTAssertEqual($0 as? ClusterNodeMetadataError, .targetUnavailable)
            }

            try fixture.change("UPDATE cluster_nodes SET certificate_generation = 1 WHERE name = 'build-worker'")
            try fixture.change("UPDATE cluster_nodes SET revoked_at_ms = 1 WHERE role = 'control'")
            XCTAssertNil(try metadata.target(nameOrUUID: "build-worker"))
            XCTAssertThrowsError(try metadata.apply(change, to: fixture.worker)) {
                XCTAssertEqual($0 as? ClusterNodeMetadataError, .targetUnavailable)
            }
        }
    }

    func testInvalidNodeMetadataRespectsJSONOutput() throws {
        let invalid = HostwrightCLI.run(
            arguments: ["node", "taint", "build-worker", "set", "dedicated", "unknown-effect", "--json"],
            environment: .live
        )
        XCTAssertEqual(invalid.exitCode, 64)
        let failure = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(invalid.standardError.utf8)) as? [String: Any])
        XCTAssertEqual(failure["code"] as? String, "HW-CLI-001")
    }

    private func withFixture(_ body: (Fixture) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(Fixture(store: SQLiteStateStore(path: root.appendingPathComponent("state.sqlite").path)))
    }

    private struct Fixture {
        let store: SQLiteStateStore
        let worker = UUID()
        let neighbor = UUID()
        var roster: ClusterNodeRepository { ClusterNodeRepository(store: store) }
        var environment: CLIEnvironment {
            var environment = CLIEnvironment.live
            environment.clusterNodeRoster = roster
            return environment
        }

        init(store: SQLiteStateStore) throws {
            self.store = store
            try store.migrate()
            _ = try ClusterControlIdentityRepository(store: store).initialize(
                productVersion: "0.0.2", hasPersistedCredentials: { false }, recover: { _, _ in nil },
                create: { cluster, node in
                    try ClusterControlCertificate(clusterUUID: cluster, nodeUUID: node, generation: 1, authorityDER: Data([1, 2, 3]))
                }
            )
            try change("""
                INSERT INTO cluster_nodes (node_uuid, name, address, condition, versions_json, labels_json, certificate_generation)
                VALUES (?, 'build-worker', '192.0.2.10:8443', 'Unknown', '{}', '{"hostwright.io/architecture":"arm64"}', 1),
                       (?, 'neighbor', '192.0.2.11:8443', 'Unknown', '{}', '{}', 1)
                """, [.text(worker.uuidString.lowercased()), .text(neighbor.uuidString.lowercased())])
        }

        func run(_ arguments: [String]) throws -> ControlResponseEnvelope {
            try ClusterNodeMetadataIntegrationTests.run(arguments, environment: environment)
        }

        func change(_ sql: String, _ bindings: [SQLiteValue] = []) throws {
            try store.withValidatedConnection { try $0.run(sql, bindings: bindings) }
        }
    }

    private static func run(_ arguments: [String], environment: CLIEnvironment) throws -> ControlResponseEnvelope {
        let route = try CLIControlRoute.classify(arguments: arguments)
        return try XCTUnwrap(CLIControlCommandExecutor.execute(request: request(route), environment: environment))
    }

    private static func request(_ route: CLIControlRoute) -> ControlRequestEnvelope {
        let id = UUID().uuidString.lowercased()
        return ControlRequestEnvelope(
            protocolRevision: .current, requestID: id, operation: route.operation, timeoutMilliseconds: 5_000,
            idempotencyKey: route.mutating ? id : nil, body: route.requestBody()
        )
    }

    private func result(_ response: ControlResponseEnvelope) throws -> CLIRunResult {
        try CLIControlResultContract.result(from: response)
    }
}
