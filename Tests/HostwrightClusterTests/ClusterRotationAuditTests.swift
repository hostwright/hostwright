import CryptoKit
import Foundation
import HostwrightControlPlane
import HostwrightState
import XCTest

@testable import HostwrightCluster

final class ClusterRotationAuditTests: XCTestCase {
    func testCancelledClusterAttemptsRecordKnownOutcomesUnderTheStateFence() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-cancelled-audit-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }

        let sides: [(ClusterExecutionWireAudit.Side, String, Bool)] = [(.control, "issued", false), (.worker, "accepted", true)]
        for (side, beginning, replied) in sides {
            let store = SQLiteStateStore(path: root.appendingPathComponent("\(side.rawValue).sqlite").path)
            try store.migrate()
            let trail = TamperEvidentAuditTrail(store: store, keyStore: InMemoryAuditSigningKeyStore())
            let audit = ClusterExecutionWireAudit(recorder: trail, subject: UUID().uuidString.lowercased(), side: side)
            let operation = UUID()
            let request = UUID()
            let worker = UUID()
            let bytes = Data("bounded audit fixture".utf8)
            let binding = ClusterExecutionWireAudit.Request(scope: .assignment, operation: operation, request: request,
                worker: worker, planSHA256: String(repeating: "a", count: 64), command: "start", payload: bytes)
            let task = Task {
                try await StateUpgradeService(store: store).withExclusiveLifecycleFence {
                    try await ClusterExecutionWireAudit.run(audit, request: binding, beginning: beginning) {
                        withUnsafeCurrentTask { $0?.cancel() }
                        if replied { return "executed" }
                        throw CancellationError()
                    } outcome: { $0 }
                }
            }

            switch await task.result {
            case .success: XCTFail("Cancelled assignment must not return a reply")
            case .failure(let error): XCTAssertTrue(error is CancellationError, "\(type(of: error))")
            }
            let export = try trail.exportVerified()
            XCTAssertEqual(try TamperEvidentAuditTrail.verifyExport(export).health, .healthy)
            let records = try JSONDecoder().decode(AuditExportBundle.self, from: export).records.map(\.record)
            XCTAssertEqual(records.map(\.outcome), [beginning, replied ? "executed" : "unconfirmed"])
            XCTAssertTrue(records.allSatisfy {
                $0.operationRef == operation.uuidString.lowercased() && $0.requestID == request.uuidString.lowercased()
            })
        }
    }

    func testRotationAuditsPairTheExactRequestWithoutRetainingCredentials() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-rotation-audit-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let controlStore = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        let workerStore = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        try controlStore.migrate()
        try workerStore.migrate()
        let control = TamperEvidentAuditTrail(store: controlStore, keyStore: InMemoryAuditSigningKeyStore())
        let worker = TamperEvidentAuditTrail(store: workerStore, keyStore: InMemoryAuditSigningKeyStore())
        let controlID = UUID().uuidString.lowercased()
        let workerID = UUID()
        let link = UUID()
        let rotation = UUID()
        let controlAudit = ClusterExecutionWireAudit(recorder: control, subject: controlID, side: .control)
        let workerAudit = ClusterExecutionWireAudit(recorder: worker, subject: controlID, side: .worker)
        let credentialFixture = Data("rotation-certificate-audit-fixture".utf8)
        let certificates = try ClusterWorkerEnrollmentCertificates(authorityDER: credentialFixture,
            nodeAgentServerDER: credentialFixture, nodeAgentClientDER: credentialFixture)
        let csr = try ClusterWorkerCertificateRequests(nodeAgentServerDER: credentialFixture, nodeAgentClientDER: credentialFixture)
        let operations: [(String, ClusterWorkerRotationWire.Action, UUID, ClusterWorkerRotationWire.Outcome)] = [
            ("prepare", .prepare, link, .prepared(.init(rotationUUID: rotation, requests: csr))),
            ("stage", .stage(rotation, certificates), rotation, .staged(rotation)),
            ("confirm", .confirm(rotation), rotation, .confirmed(rotation)),
        ]
        for (_, action, operation, outcome) in operations {
            let request = ClusterWorkerRotationWire.Request(id: UUID(), clusterOperationUUID: operation, action: action)
            let bytes = try ControlPlaneCanonicalJSON.encode(request)
            let received = try JSONDecoder().decode(ClusterWorkerRotationWire.Request.self, from: bytes)
            try received.requireMatchingLink(link)
            let confirmed = try await ClusterExecutionWireAudit.run(
                controlAudit, request: request.auditRequest(worker: workerID, payload: bytes), beginning: "issued"
            ) {
                let reply = try await ClusterExecutionWireAudit.run(
                    workerAudit, request: received.auditRequest(worker: workerID, payload: bytes), beginning: "accepted"
                ) {
                    ClusterWorkerRotationWire.Reply(id: received.id, clusterOperationUUID: received.clusterOperationUUID, outcome: outcome)
                } outcome: { $0.outcome.auditResult }
                try reply.requireMatching(request)
                return reply.outcome
            } outcome: { $0.auditResult }
            XCTAssertEqual(confirmed.auditResult, outcome.auditResult)
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            for trail in [control, worker] {
                let export = try trail.exportVerified()
                XCTAssertEqual(try TamperEvidentAuditTrail.verifyExport(export).health, .healthy)
                XCTAssertFalse(String(decoding: export, as: UTF8.self).contains(credentialFixture.base64EncodedString()))
                let records = try JSONDecoder().decode(AuditExportBundle.self, from: export).records.map(\.record)
                    .filter { $0.requestID == request.id.uuidString.lowercased() }
                XCTAssertEqual(records.count, 2)
                for record in records {
                    XCTAssertEqual(record.subjectID, controlID)
                    XCTAssertEqual(record.target, "cluster.node.\(workerID.uuidString.lowercased())")
                    XCTAssertEqual(record.operationRef, operation.uuidString.lowercased())
                    XCTAssertEqual(record.payloadDigest, "sha256:\(digest)")
                }
            }
        }
        for (trail, start) in [(control, "issued"), (worker, "accepted")] {
            let records = try JSONDecoder().decode(AuditExportBundle.self, from: trail.exportVerified()).records.map(\.record)
            XCTAssertEqual(records.map(\.reasonCode), operations.flatMap { command, _, _, outcome in
                ["cluster.rotation.\(command).\(start)", "cluster.rotation.\(command).\(outcome.auditResult)"]
            })
        }
    }

    func testRotationReplyMustMatchTheRequestedPhaseAndRotation() throws {
        let rotation = UUID()
        let request = ClusterWorkerRotationWire.Request(id: UUID(), clusterOperationUUID: rotation, action: .confirm(rotation))
        for outcome in [ClusterWorkerRotationWire.Outcome.staged(rotation), .confirmed(UUID())] {
            let reply = ClusterWorkerRotationWire.Reply(id: request.id, clusterOperationUUID: rotation, outcome: outcome)
            XCTAssertThrowsError(try reply.requireMatching(request)) {
                XCTAssertEqual($0 as? ClusterEnrolledLinkError, .invalidHandshake)
            }
        }
    }
}
