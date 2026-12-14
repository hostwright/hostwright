import CryptoKit
import Foundation
import XCTest
@testable import HostwrightDaemon

final class ControlSchedulerConfigurationTests: XCTestCase {
    func testControlWithoutDaemonManifestHasStableDistinctDigest() throws {
        let none = try LocalLifecycleScheduler.configDigest(path: "", isControl: true)
        XCTAssertEqual(none, try LocalLifecycleScheduler.configDigest(path: "", isControl: true))
        XCTAssertEqual(none.count, 64)
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        for control in [false, true] {
            XCTAssertThrowsError(try LocalLifecycleScheduler.configDigest(path: path.path, isControl: control))
        }
        for bytes in [Data(), Data("version: 3".utf8)] {
            try bytes.write(to: path)
            let expected = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            XCTAssertNotEqual(none, expected)
            for control in [false, true] {
                XCTAssertEqual(try LocalLifecycleScheduler.configDigest(path: path.path, isControl: control), expected)
            }
        }
    }
}
