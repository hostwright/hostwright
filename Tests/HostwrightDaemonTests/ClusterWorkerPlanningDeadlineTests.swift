import Foundation
@testable import HostwrightCluster
@testable import HostwrightState
import XCTest

final class ClusterWorkerPlanningDeadlineTests: XCTestCase {
    func testAuthenticatedPlanningCanOutlastTheHeartbeatExchange() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-plan-deadline-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let control = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        let worker = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        try control.migrate()
        try worker.migrate()
        let fixture = try MeasuredWorkerLink(controlStore: control)
        let digest = String(repeating: "a", count: 64)
        let binding = try ClusterAssignmentBinding(
            assignmentUUID: UUID(), projectUUID: UUID(), generation: 1, fencingToken: UUID(),
            manifestSHA256: digest, placementMapSHA256: digest, nodePlanSHA256: digest)
        let offer = try ClusterAssignmentOffer(
            assignmentUUID: binding.assignmentUUID, projectUUID: binding.projectUUID, generation: 1,
            fencingToken: binding.fencingToken, inputs: ClusterAssignmentRecoveryInputs(
                canonicalManifest: "version: 3\nproject: demo\n", canonicalPlacementMapJSON: "{\"replicas\":[]}"))
        try await fixture.withSession(workerStore: worker, planSlice: { _, _ in
            try await Task.sleep(for: .milliseconds(1250))
            return digest
        }, workerExchangeTimeout: .seconds(1)) { session, _ in
            for initial in [true, false] {
                let request = try ClusterWorkerPlanSliceRequest(
                    targetNodeUUID: fixture.workerID, operationUUID: UUID(),
                    binding: initial ? nil : binding, offer: initial ? offer : nil,
                    command: .up, timeoutSeconds: initial ? 10 : 90, parallelism: 1,
                    assignmentGenerations: [fixture.workerID: 1])
                XCTAssertEqual(request.planningTimeout, .seconds(initial ? 10 : 30))
                let result = try await session.planSlice(request, timeout: request.planningTimeout)
                XCTAssertEqual(result, digest)
            }
        }
    }
}
