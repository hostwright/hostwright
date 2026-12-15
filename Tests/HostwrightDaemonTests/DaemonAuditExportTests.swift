import Foundation
import HostwrightControlPlane
import HostwrightState
import XCTest
@testable import HostwrightCommandTransport
@testable import HostwrightDaemon

final class DaemonAuditExportTests: XCTestCase {
    private let owner = LocalSubject(identifier: "owner", userID: 502, codeIdentityHash: "cli")

    func testBoundedPagesRejectChangedPeerOffsetAndExpiry() throws {
        let source = Data(repeating: 9, count: AuditExportLimits.chunkBytes * 2 + 73)
        let service = DaemonAuditExport()
        let now = ContinuousClock.now
        let first = ControlRequestEnvelope(requestID: "start", operation: "audit.export", timeoutMilliseconds: 30_000,
                                           body: .object(["offset": .integer(0)]))
        let response = try service.response(request: first, subject: owner, now: { now }) { source }
        try ControlPlaneContract.validateResponseOrFrameByteCount(ControlPlaneCanonicalJSON.encode(response).count)
        guard case .object(let fields)? = response.result, let id = fields["snapshot"] else { return XCTFail() }
        let other = LocalSubject(identifier: "owner", userID: 502, codeIdentityHash: "other")
        func page(_ subject: LocalSubject, _ offset: Int, at time: ContinuousClock.Instant) throws -> ControlResponseStatus {
            let request = ControlRequestEnvelope(requestID: "read", operation: "audit.export", timeoutMilliseconds: 30_000,
                body: .object(["offset": .integer(Int64(offset)), "snapshot": id]))
            return try service.response(request: request, subject: subject, now: { time }) {
                XCTFail("Continuation must not regenerate the snapshot")
                return Data()
            }.status
        }
        let step = AuditExportLimits.chunkBytes
        XCTAssertEqual(try page(other, step, at: now), .rejected)
        XCTAssertEqual(try page(owner, step + 1, at: now), .rejected)
        XCTAssertEqual(try page(owner, step, at: now), .completed)
        XCTAssertEqual(try page(owner, step, at: now), .rejected)
        XCTAssertEqual(try page(owner, 2 * step, at: now.advanced(by: .seconds(181))), .rejected)
    }

    func testPagedTransportReassemblesOneSnapshotAndWithholdsUnverifiedOutput() throws {
        let source = Data(repeating: 8, count: 1_100_000)
        let service = DaemonAuditExport()
        var environment = HostwrightCommandTransportEnvironment.live
        environment.socketPath = { "/test/owner.sock" }
        environment.persistentSend = { [owner] socket, request in
            XCTAssertEqual(socket, "/test/owner.sock")
            XCTAssertEqual(request.operation, "audit.export")
            let result = try service.response(request: request, subject: owner) { source }
            try ControlPlaneContract.validateResponseOrFrameByteCount(ControlPlaneCanonicalJSON.encode(result).count)
            return result
        }
        XCTAssertEqual(try HostwrightCommandRunner.readAuditPages(socket: "/test/owner.sock", environment: environment), source)
        let invalid = HostwrightCommandRunner.run(arguments: ["audit", "export"], environment: environment)
        XCTAssertNotEqual(invalid.exitCode, 0)
        XCTAssertTrue(invalid.standardOutput.isEmpty)
        environment.persistentSend = { _, _ in XCTFail("Wrong socket"); throw AuditTrailError.anchorMismatch }
        XCTAssertEqual(HostwrightCommandRunner.run(arguments: ["audit", "export", "--socket", "/other"],
                                                  environment: environment).exitCode, 64)
    }

    func testOwnerCommandReturnsExactSignedBytesWithoutBootstrap() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SQLiteStateStore(path: directory.appendingPathComponent("audit.sqlite").path)
        try store.migrate()
        let trail = TamperEvidentAuditTrail(store: store, keyStore: InMemoryAuditSigningKeyStore())
        _ = try trail.append(.init(subjectID: "owner", requestID: "owner-export", target: "cluster",
            action: .operation, outcome: "accepted", reasonCode: "accepted", payloadDigest: "sha256:" + String(repeating: "a", count: 64)))
        let bytes = try trail.exportVerified()
        var environment = HostwrightCommandTransportEnvironment.live
        environment.socketPath = { "/test/owner.sock" }
        environment.bootstrapSend = { _ in XCTFail("No bootstrap fallback"); throw AuditTrailError.anchorMismatch }
        let service = DaemonAuditExport()
        environment.persistentSend = { [owner] _, request in
            try service.response(request: request, subject: owner) { bytes }
        }
        let args = ["audit", "export", "--socket", "/test/owner.sock"]
        let result = HostwrightCommandRunner.run(arguments: args, environment: environment)
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(Data(result.standardOutput.utf8), bytes)
        environment.persistentSend = { _, _ in throw AuditTrailError.anchorMismatch }
        let denied = HostwrightCommandRunner.run(arguments: args, environment: environment)
        XCTAssertNotEqual(denied.exitCode, 0)
        XCTAssertTrue(denied.standardOutput.isEmpty)
    }
}
