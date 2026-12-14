#if HOSTWRIGHT_TEST_RUNTIME
import Foundation
import XCTest
@testable import HostwrightDaemon

extension TestRuntimeFlavorTests {
    func testRecordingKeychainRequiresExplicitWorkerScope() throws {
        let home = try makeNodeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let base = try nodeArguments(home, iterations: 1)
        let listener = [
            "--role", "worker", "--cluster-bind-interface", "lo0", "--cluster-bind-address", "127.0.0.1",
            "--cluster-bind-port", "8443", "--cluster-allow-peer", "127.0.0.1/32"
        ]
        XCTAssertNil(try HostwrightTestRuntimeCommand.node(arguments: base + listener).keychainHome)
        var isolated = base
        isolated.insert("--node-keychain", at: 2)
        XCTAssertThrowsError(try HostwrightTestRuntimeCommand.node(arguments: isolated))
        XCTAssertThrowsError(try HostwrightTestRuntimeCommand.node(arguments: isolated + ["--role", "control"]))
        let worker = isolated + listener
        XCTAssertEqual(try HostwrightTestRuntimeCommand.node(arguments: worker).keychainHome?.path, home.path)
        XCTAssertThrowsError(try HostwrightTestRuntimeCommand.node(arguments: worker + ["--cluster-secret-delivery"]))
    }

    func testRecordingKeychainRejectsMissingSharedOrLinkedFilesBeforeOpening() throws {
        let home = try makeNodeHome()
        let files = FileManager.default
        defer { try? files.removeItem(at: home) }
        let file = home.appendingPathComponent("worker.keychain-db")
        let target = home.appendingPathComponent("target")
        func refused() {
            XCTAssertThrowsError(try HostwrightTestRuntimeCommand.openWorkerKeychain(in: home)) {
                XCTAssertTrue(String(describing: $0).contains("single-link"))
            }
        }
        refused()
        XCTAssertTrue(files.createFile(atPath: target.path, contents: Data(), attributes: [.posixPermissions: 0o600]))
        try files.createSymbolicLink(at: file, withDestinationURL: target)
        refused()
        try files.removeItem(at: file)
        try files.linkItem(at: target, to: file)
        refused()
        try files.removeItem(at: target)
        try files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        refused()
    }
}
#endif
