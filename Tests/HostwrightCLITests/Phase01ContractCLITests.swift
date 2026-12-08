import Foundation
import HostwrightControlPlane
import XCTest
@testable import HostwrightCLI
@testable import HostwrightCore

final class Phase01ContractCLITests: XCTestCase {
    func testParserRecognizesCapabilitiesAndMigrationPreview() throws {
        XCTAssertEqual(try CLICommand.parse(arguments: ["capabilities"]), .capabilities(output: .text))
        XCTAssertEqual(try CLICommand.parse(arguments: ["capabilities", "--json"]), .capabilities(output: .json))
        XCTAssertEqual(
            try CLICommand.parse(arguments: ["migrate", "preview", "legacy.yaml", "--output", "json"]),
            .migrateManifestPreview(path: "legacy.yaml", output: .json)
        )
        XCTAssertThrowsError(try CLICommand.parse(arguments: ["migrate", "apply", "legacy.yaml"]))
    }

    func testCapabilitiesJSONIsStableAndMachineReadable() throws {
        let first = HostwrightCLI.run(arguments: ["capabilities", "--json"])
        let second = HostwrightCLI.run(arguments: ["capabilities", "--json"])

        XCTAssertEqual(first.exitCode, 0)
        XCTAssertEqual(first.standardError, "")
        XCTAssertEqual(first.standardOutput, second.standardOutput)
        let report = try JSONDecoder().decode(HostwrightCapabilityReport.self, from: Data(first.standardOutput.utf8))
        XCTAssertEqual(report.productVersion, HostwrightIdentity.version)
        XCTAssertEqual(report.releaseTarget, HostwrightIdentity.releaseTarget)
        XCTAssertEqual(report.contracts.controlAPI, ControlPlaneContract.apiVersion)
        XCTAssertEqual(report.contracts.controlAPIRevision, ControlProtocolCompatibility.currentRevision.rawValue)
        XCTAssertEqual(report.contracts.clusterProtocol, HostwrightContractVersions.clusterProtocol)
        XCTAssertEqual(report.contracts.stateSchema, HostwrightContractVersions.stateSchema)
        XCTAssertEqual(report.capabilities.first { $0.identifier == "multi-host.cluster" }?.state, .experimental)
    }

    func testCapabilitiesJSONReportsDaemonClusterSecretFlag() throws {
        var environment = CLIEnvironment.live
        for enabled in [false, true] {
            environment.clusterSecretDeliveryEnabled = enabled
            let output = HostwrightCLI.run(arguments: ["capabilities", "--json"], environment: environment)
            XCTAssertEqual(output.exitCode, 0)
            let report = try JSONDecoder().decode(HostwrightCapabilityReport.self, from: Data(output.standardOutput.utf8))
            XCTAssertEqual(report.featureFlags?["cluster.secretDelivery"], enabled)
        }
    }

    func testCapabilitiesTextShowsTheCurrentControlAndClusterRevisions() {
        let report = HostwrightCLI.run(arguments: ["capabilities"])
        XCTAssertEqual(report.exitCode, 0)
        XCTAssertTrue(report.standardOutput.contains("control API v2.3, cluster protocol v1"))
        XCTAssertTrue(report.standardOutput.contains("multi-host.cluster\texperimental"))
    }

    func testMigrationPreviewIsReadOnlyAndFailsClosedWithoutExplicitCapacity() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hostwright-migrate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let manifestURL = directory.appendingPathComponent("hostwright.yaml")
        let source = "version: 1\nproject: demo\nservices:\n  api:\n    image: local/demo:latest\n"
        try source.write(to: manifestURL, atomically: true, encoding: .utf8)

        let result = HostwrightCLI.run(arguments: ["migrate", "preview", manifestURL.path, "--output", "json"])

        XCTAssertEqual(result.exitCode, CLIExitCode.validation.rawValue)
        XCTAssertEqual(result.standardOutput, "")
        XCTAssertEqual(try String(contentsOf: manifestURL, encoding: .utf8), source)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.standardError.utf8)) as? [String: Any])
        XCTAssertEqual(object["kind"] as? String, "error")
        XCTAssertEqual(object["code"] as? String, HostwrightErrorCode.manifestValidationFailed.rawValue)
        let issues = try XCTUnwrap(object["issues"] as? [[String: Any]])
        XCTAssertTrue(issues.contains {
            ($0["message"] as? String)?.contains("requires an explicit CPU and memory requests/limits contract") == true
        })
    }
}
