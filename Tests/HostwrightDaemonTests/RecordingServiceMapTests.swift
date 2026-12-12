#if HOSTWRIGHT_TEST_RUNTIME
import Foundation
import XCTest
@testable import HostwrightDaemon

extension TestRuntimeFlavorTests {
    func testPrivateServiceMapPinsOneProjectAndServicePerUnprivilegedPort() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: home) }
        let project = UUID()
        let file = home.appendingPathComponent(RecordingServiceMap.filename)
        let missing = try RecordingServiceMap.load(home: home)
        XCTAssertThrowsError(try missing.require(project: project, service: "web", port: 8080))
        let entry = RecordingServiceMap.Entry(projectUUID: project, service: "web", port: 8080)
        func write(_ entries: [RecordingServiceMap.Entry]) throws {
            try JSONEncoder().encode(entries).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
        try write([.init(projectUUID: project, service: "web", port: 8080, localPort: 18080)])
        let mapped = try RecordingServiceMap.load(home: home)
        XCTAssertEqual(try mapped.require(project: project, service: "web", port: 8080), 18080)
        XCTAssertThrowsError(try mapped.require(project: project, service: "web", port: 18080))
        try write([.init(projectUUID: project, service: "web", port: 8080, localPort: 80)])
        XCTAssertThrowsError(try RecordingServiceMap.load(home: home))
        try write([entry, .init(projectUUID: project, service: "db", port: 8081, localPort: 8080)])
        XCTAssertThrowsError(try RecordingServiceMap.load(home: home))
        try write([entry])
        let map = try RecordingServiceMap.load(home: home)
        try map.require(project: project, service: "web", port: 8080)
        XCTAssertThrowsError(try map.require(project: UUID(), service: "web", port: 8080))
        XCTAssertThrowsError(try map.require(project: project, service: "other", port: 8080))
        XCTAssertThrowsError(try map.require(project: project, service: "web", port: 8081))
        try write([entry, .init(projectUUID: UUID(), service: "web", port: 8080)])
        XCTAssertThrowsError(try RecordingServiceMap.load(home: home))
        try write([.init(projectUUID: project, service: "web", port: 80)])
        XCTAssertThrowsError(try RecordingServiceMap.load(home: home))
        try write([entry])
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        XCTAssertThrowsError(try RecordingServiceMap.load(home: home))
        try write([entry])
        let target = home.appendingPathComponent("another-file")
        try FileManager.default.moveItem(at: file, to: target)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
        XCTAssertThrowsError(try RecordingServiceMap.load(home: home))
    }
}
#endif
