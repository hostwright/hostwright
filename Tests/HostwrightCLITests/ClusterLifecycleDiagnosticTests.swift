import Foundation
import HostwrightCluster
import HostwrightCore
@testable import HostwrightCLI
import XCTest

final class ClusterLifecycleDiagnosticTests: XCTestCase {
    func testLinkLossDuringPreviewReportsUnavailableWithoutExposingTransportErrors() throws {
        for failure in [ClusterQUICLinkError.timedOut, .closed] {
            try check(failure, flags: ["--dry-run"], expectedCode: "HW-DAEMON-102", exit: 69)
        }
    }

    func testLinkLossDuringConfirmationWarnsAboutPossibleEffects() throws {
        for failure in [ClusterQUICLinkError.timedOut, .closed] {
            try check(failure, flags: ["--confirm-plan", String(repeating: "a", count: 64)],
                      expectedCode: "HW-DAEMON-106", exit: 72)
        }
    }

    func testAuthorizationDenialRetainsItsDiagnostic() throws {
        try check(HostwrightDiagnostic(code: .daemonDenied, message: "Denied by operator policy."),
                  flags: ["--dry-run"], expectedCode: "HW-DAEMON-104", exit: 71)
    }

    private func check(_ failure: any Error, flags: [String], expectedCode: String, exit: Int) throws {
        var environment = CLIEnvironment.live.authorizingClusterLifecycle(as: "operator")
        environment.readBoundedTextFile = { _, _ in "version: 3\nproject: test\n" }
        environment.runClusterLifecycle = { _, _, _, _ in throw failure }
        let reply = HostwrightCLI.run(
            arguments: ["up", "hostwright.yaml", "--cluster", "--json"] + flags,
            environment: environment)
        XCTAssertEqual(Int(reply.exitCode), exit)
        XCTAssertTrue(reply.standardOutput.isEmpty)
        let diagnostic = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(reply.standardError.utf8)) as? [String: Any])
        XCTAssertEqual(diagnostic["kind"] as? String, "error")
        XCTAssertEqual(diagnostic["code"] as? String, expectedCode)
        XCTAssertEqual(diagnostic["exitCode"] as? Int, exit)
        let message = try XCTUnwrap(diagnostic["message"] as? String)
        XCTAssertFalse(message.contains("timedOut"))
        if exit == 72 { XCTAssertTrue(message.contains("status --cluster")) }
    }
}
