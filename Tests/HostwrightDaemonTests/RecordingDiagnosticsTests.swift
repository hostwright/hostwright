#if HOSTWRIGHT_TEST_RUNTIME
import Foundation
import HostwrightCLI
import HostwrightState
import XCTest
@testable import HostwrightDaemon

extension TestRuntimeFlavorTests {
    func testRecordingWorkerDiagnosticsRequirePrivateNewFileAndSecretDelivery() throws {
        let home = try makeNodeHome()
        let files = FileManager.default
        defer { try? files.removeItem(at: home) }
        let base = try nodeArguments(home, iterations: 1)
        let worker = base + [
            "--role", "worker", "--cluster-bind-interface", "lo0", "--cluster-bind-address", "127.0.0.1",
            "--cluster-bind-port", "8443", "--cluster-allow-peer", "127.0.0.1/32"
        ]
        XCTAssertNil(try HostwrightTestRuntimeCommand.node(arguments: base).environment.recordingDiagnosticsWriter)
        XCTAssertNil(try HostwrightTestRuntimeCommand.node(arguments: worker).environment.recordingDiagnosticsWriter)
        let node = try HostwrightTestRuntimeCommand.node(arguments: worker + ["--cluster-secret-delivery"])
        let output = home.appendingPathComponent("diagnostics.txt")
        let other = home.appendingPathComponent("other")
        let store = SQLiteStateStore(configuration: node.configuration.stateStoreConfiguration)
        try store.migrate()
        func export(_ path: String) -> CLIRunResult {
            HostwrightCLI.run(arguments: ["diagnostics", "--bundle", path], environment: node.environment)
        }
        XCTAssertThrowsError(try node.environment.writeNewTextFile(output.path, "unrelated"))
        XCTAssertNotEqual(export(other.path).exitCode, 0)
        try files.createSymbolicLink(at: output, withDestinationURL: other)
        XCTAssertNotEqual(export(output.path).exitCode, 0)
        XCTAssertFalse(files.fileExists(atPath: other.path))
        try files.removeItem(at: output)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: home.path)
        XCTAssertNotEqual(export(output.path).exitCode, 0)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: home.path)
        let result = export(output.path)
        XCTAssertEqual(result.exitCode, 0, result.standardError)
        let original = try Data(contentsOf: output)
        let document = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
        XCTAssertEqual(document["kind"] as? String, "diagnostics")
        XCTAssertEqual(try files.attributesOfItem(atPath: output.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertNotEqual(export(output.path).exitCode, 0)
        XCTAssertEqual(try Data(contentsOf: output), original)
    }
}
#endif
