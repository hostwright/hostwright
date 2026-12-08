import Foundation
import HostwrightCluster
import HostwrightSecrets
import HostwrightState
import Synchronization
import XCTest
@testable import HostwrightDaemon

final class DaemonClusterWorkerSecretStageTests: XCTestCase {
    func testEnrolledLinkBindsStagingReceiptToCurrentWorkerAssignmentAndLink() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-secret-stage-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let control = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        let store = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        try control.migrate()
        try store.migrate()
        let worker = try MeasuredWorkerLink(controlStore: control)
        let node = worker.workerID
        let project = UUID()
        let operation = UUID()
        let confirmation = String(repeating: "a", count: 64)
        let offer = try ClusterAssignmentOffer(
            assignmentUUID: UUID(), projectUUID: project, generation: 1, fencingToken: UUID(),
            inputs: .init(canonicalManifest: "version: 3\nproject: stage\n", canonicalPlacementMapJSON: "{\"replicas\":[]}")
        )
        let binding = try ClusterSecretBindingScope(
            assignmentUUID: offer.assignmentUUID, projectUUID: project, nodeUUID: node,
            workloadUUID: UUID(), generation: 2, serviceName: "web", name: "TOKEN"
        )
        let receipt = ClusterWorkerSecretStageReceipt(
            operationUUID: operation, nodeUUID: node, assignmentUUID: offer.assignmentUUID,
            nodePlanSHA256: confirmation, bindings: [binding]
        )
        let confirmed = try offer.confirmed(nodePlanSHA256: confirmation)
        let values = Mutex<[Int]>([])
        let calls = Mutex(0)
        func request(_ target: UUID = node, operation id: UUID = operation) throws -> ClusterWorkerPlanSliceRequest {
            try .init(targetNodeUUID: target, operationUUID: id, offer: offer, command: .up,
                      timeoutSeconds: 10, parallelism: 1, assignmentGenerations: [target: 1])
        }
        try await worker.withSession(workerStore: store, stageSecrets: { incoming, hash, handoff, requireLive in
            try requireLive()
            XCTAssertEqual(handoff.nodeID, ClusterNodeID(uuid: worker.authority.controlNodeUUID))
            XCTAssertEqual(incoming.offer, offer)
            XCTAssertEqual(hash, confirmation)
            calls.withLock { $0 += 1 }
            return receipt
        }, authorizeSecretInstall: { request, handoff, requireLive in
            try requireLive()
            XCTAssertEqual(handoff.nodeID, ClusterNodeID(uuid: worker.authority.controlNodeUUID))
            guard request.binding == confirmed, request.scope == binding, request.operationUUID == operation else {
                throw ClusterEnrolledLinkError.unauthorizedPeer
            }
            return { value in values.withLock { $0.append(value.byteCount) } }
        }) { session, timeout in
            do {
                _ = try await session.stageSecrets(request(), confirmation: confirmation, timeout: timeout, authorize: {})
                XCTFail("A link without an accepted release-bearing heartbeat must refuse secret staging.")
            } catch let error as ClusterNodeSessionError {
                XCTAssertEqual(error, .versionSkew)
            }
            let report = try await session.readMeasuredCompatibleCapacity(timeout: timeout)
            _ = session.sampleAcceptedHeartbeat(report, at: nil)
            do {
                _ = try await session.stageSecrets(request(UUID()), confirmation: confirmation, timeout: timeout, authorize: {})
                XCTFail("Secret staging must target the authenticated worker.")
            } catch let error as ClusterEnrolledLinkError {
                XCTAssertEqual(error, .unauthorizedPeer)
            }
            XCTAssertEqual(calls.withLock { $0 }, 0)
            do {
                _ = try await session.stageSecrets(request(operation: UUID()), confirmation: confirmation, timeout: timeout, authorize: {})
                XCTFail("A receipt for another operation must not complete staging.")
            } catch {}
            XCTAssertEqual(calls.withLock { $0 }, 1)

            let acknowledged = try await session.stageSecrets(request(), confirmation: confirmation, timeout: timeout, authorize: {})
            XCTAssertEqual(acknowledged, receipt)

            enum Rejected: Error { case fenced }
            do {
                _ = try await session.stageSecrets(request(), confirmation: confirmation, timeout: timeout, authorize: {
                    if calls.withLock({ $0 }) == 3 { throw Rejected.fenced }
                })
                XCTFail("Control must withhold the receipt if authorization changes after sending.")
            } catch {
                XCTAssertEqual(error as? Rejected, .fenced)
            }
            XCTAssertEqual(calls.withLock { $0 }, 3)

            let install = ClusterWorkerSecretInstallRequest(operationUUID: operation, binding: confirmed, scope: binding)
            do {
                let unauthorized = ClusterWorkerSecretInstallRequest(operationUUID: UUID(), binding: confirmed, scope: binding)
                try await session.installSecret(HostwrightSecretValue("unapproved"), request: unauthorized, timeout: timeout, authorize: {})
                XCTFail("The receiving worker accepted unauthorized install metadata.")
            } catch {}
            XCTAssertTrue(values.withLock { $0.isEmpty })

            let valueChecks = Mutex(0)
            do {
                try await session.installSecret(HostwrightSecretValue("blocked"), request: install, timeout: timeout, authorize: {
                    if valueChecks.withLock({ $0 += 1; return $0 }) == 4 { throw Rejected.fenced }
                })
                XCTFail("Control must check current authorization immediately before sending secret bytes.")
            } catch {
                XCTAssertEqual(error as? Rejected, .fenced)
            }
            XCTAssertTrue(values.withLock { $0.isEmpty })
            try await session.installSecret(HostwrightSecretValue(""), request: install, timeout: timeout, authorize: {})
            let largest = try HostwrightSecretValue(String(repeating: "a", count: HostwrightSecretValue.maximumByteCount))
            try await session.installSecret(largest, request: install, timeout: timeout, authorize: {})
            XCTAssertEqual(values.withLock { $0 }, [0, HostwrightSecretValue.maximumByteCount])
        }
    }
}
