import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightCommandTransport
import HostwrightControlPlane
import HostwrightCore
import HostwrightState
import XCTest

final class ClusterControlV23GoldenTests: XCTestCase {
    func testNodeListWireGoldensMatchCurrentRouteAndEmptyRoster() throws {
        let contractRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("contracts/v0.0.3", isDirectory: true)
        let request = try Phase09StrictDecoder.decode(
            ControlRequestEnvelope.self,
            from: Data(contentsOf: contractRoot.appendingPathComponent("node-list-control-request-v2.3.json")),
            allowedKeys: ["apiVersion", "protocolRevision", "requestID", "operation", "timeoutMilliseconds", "idempotencyKey", "body"],
            requiredKeys: ["apiVersion", "protocolRevision", "requestID", "operation", "timeoutMilliseconds", "body"]
        )
        try request.validate()
        XCTAssertEqual(request.protocolRevision, .current)
        XCTAssertEqual(ControlProtocolCompatibility.requiredRevision(for: request.operation), .current)
        XCTAssertNil(request.idempotencyKey)
        let route = try CLIControlRoute.classify(arguments: ["node", "list", "--json"])
        XCTAssertEqual(request.operation, route.operation)
        XCTAssertEqual(request.body, route.requestBody())
        XCTAssertEqual(try CLIControlRoute.validate(request: request), route)
        XCTAssertFalse(route.mutating)
        XCTAssertTrue(ControlProtocolCompatibility.acceptsRequest(operation: request.operation, revision: .current))
        for previous in [ControlProtocolRevision.previous, .scheduler] {
            XCTAssertFalse(ControlProtocolCompatibility.acceptsRequest(operation: request.operation, revision: previous))
        }

        let response = try Phase09StrictDecoder.decode(
            ControlResponseEnvelope.self,
            from: Data(contentsOf: contractRoot.appendingPathComponent("node-list-control-response-v2.3.json")),
            allowedKeys: ["apiVersion", "protocolRevision", "requestID", "status", "reasonCode", "operationRef", "result", "error"],
            requiredKeys: ["apiVersion", "protocolRevision", "requestID", "status", "reasonCode", "result"]
        )
        try response.validate()
        XCTAssertEqual(response.protocolRevision, request.protocolRevision)
        XCTAssertEqual(response.requestID, request.requestID)
        XCTAssertEqual(response.status, .completed)
        XCTAssertNil(response.operationRef)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hostwright-control-golden-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SQLiteStateStore(path: root.appendingPathComponent("state.sqlite").path)
        try store.migrate()
        var environment = CLIEnvironment.live
        environment.clusterNodeRoster = ClusterNodeRepository(store: store)
        let actual = try XCTUnwrap(CLIControlCommandExecutor.execute(request: request, environment: environment))
        // The persistent server echoes the request revision after the command executor returns.
        XCTAssertEqual(actual.requestID, response.requestID)
        XCTAssertEqual(actual.status, response.status)
        XCTAssertEqual(actual.reasonCode, response.reasonCode)
        XCTAssertEqual(actual.result, response.result)
        XCTAssertEqual(try CLIControlResultContract.result(from: response), try CLIControlResultContract.result(from: actual))
    }

    func testClusterProtocolVersionMatchesTheNativeALPN() {
        XCTAssertEqual(ClusterLinkTLSConfiguration.applicationProtocol, "hostwright-cluster-link/\(HostwrightContractVersions.clusterProtocol)")
    }
}
