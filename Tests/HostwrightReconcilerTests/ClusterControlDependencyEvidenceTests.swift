import Foundation
@testable import HostwrightReconciler
import HostwrightState
import Synchronization
import XCTest

final class ClusterControlDependencyEvidenceTests: XCTestCase {
    func testControlLifecycleHoldsANodeUntilItsWorkerGatePasses() throws {
        let now = Date(timeIntervalSince1970: 100)
        let operation = UUID()
        let project = UUID()
        let control = UUID()
        let localPlacement = try ClusterOwnershipPlacement(nodeUUID: control, placementID: UUID(), epoch: 1)
        let target = try ClusterDependencyTarget(projectUUID: project, nodeUUID: UUID(), placementID: UUID(),
                                                 placementEpoch: 1, assignmentGeneration: 1)
        let gate = ClusterLifecycleDependencyGate(waitingPlacementID: localPlacement.placementID, required: target, condition: .ready)
        let inputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: "project: mixed", canonicalPlacementMapJSON: "{}")
        let fence = UUID()
        let scope = ClusterLifecyclePlanScope(nodeUUID: control, assignmentGeneration: 1, placementMapSHA256: inputs.placementMapSHA256,
                                              fencingToken: fence, operationUUID: operation, remoteGates: [gate])
        let node = try LifecyclePlanNode(key: "start-local", action: .start, serviceName: "web", resourceIdentifier: "local-web",
            resourceUUID: UUID().uuidString.lowercased(), resourceGeneration: 1, fencingToken: fence.uuidString.lowercased(), clusterPlacement: localPlacement)
        let digest = String(repeating: "a", count: 64)
        let plan = try LifecyclePlan(command: .up, projectID: "project-mixed", projectName: "mixed",
            projectResourceUUID: project.uuidString.lowercased(), projectGeneration: 1, providerID: .appleContainerCLI, providerGeneration: 1,
            manifestSHA256: inputs.manifestSHA256, observationSHA256: digest, capabilitySHA256: digest, nodes: [node], clusterScope: scope)
        let binding = try ClusterAssignmentBinding(assignmentUUID: UUID(), projectUUID: project, generation: 1, fencingToken: fence,
            manifestSHA256: inputs.manifestSHA256, placementMapSHA256: inputs.placementMapSHA256, nodePlanSHA256: plan.planSHA256)
        let assignment = ClusterAcceptedAssignment(binding: binding, inputs: inputs, nodeUUID: control,
                                                   controlNodeUUID: control, clusterOperationUUID: operation)
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("hw-gate-\(UUID()).sqlite").path
        func authority(_ facts: [ClusterDependencyFact]) throws -> ClusterAssignedLifecycleAuthority {
            try ClusterAssignedLifecycleAuthority(controlAssignment: assignment, store: SQLiteStateStore(path: path), plan: plan,
                controlEvidence: ClusterControlDependencyEvidence(facts: facts, now: now, validateSources: {}), validateCurrent: {})
        }
        XCTAssertEqual(try authority([]).blockedNodes(in: plan.nodes, plan: plan, now: now).map(\.key), [node.key])
        let ready = ClusterDependencyFact(clusterOperationUUID: operation, target: target, sequence: 1, state: .ready,
                                          observedAtMilliseconds: 100_000, resourceUUID: UUID(), restartVerified: nil)
        XCTAssertTrue(try authority([ready]).blockedNodes(in: plan.nodes, plan: plan, now: now).isEmpty)
    }

    func testControlEvidenceBindsConfirmedGateAndFreshAuthorizedSource() throws {
        let now = Date(timeIntervalSince1970: 100)
        let operation = UUID()
        let target = try ClusterDependencyTarget(projectUUID: UUID(), nodeUUID: UUID(), placementID: UUID(),
                                                 placementEpoch: 1, assignmentGeneration: 2)
        let gate = ClusterLifecycleDependencyGate(waitingPlacementID: UUID(), required: target, condition: .ready)
        let stopGate = ClusterLifecycleDependencyGate(waitingPlacementID: gate.waitingPlacementID, required: target, condition: .stopped)
        let upstreamActive = Mutex(true)
        let fact = ClusterDependencyFact(clusterOperationUUID: operation, target: target, sequence: 1, state: .ready,
                                         observedAtMilliseconds: 100_000, resourceUUID: UUID(), restartVerified: nil)
        let evidence = try ClusterControlDependencyEvidence(facts: [fact], now: now) {
            guard upstreamActive.withLock({ $0 }) else { throw ClusterDependencyFactError.unauthorizedSource }
        }
        func scope(operation: UUID, gates: [ClusterLifecycleDependencyGate]) -> ClusterLifecyclePlanScope {
            .init(nodeUUID: UUID(), assignmentGeneration: 2, placementMapSHA256: String(repeating: "b", count: 64),
                  fencingToken: UUID(), operationUUID: operation, remoteGates: gates)
        }
        try evidence.requireScope(scope(operation: operation, gates: [gate]))
        XCTAssertThrowsError(try evidence.requireScope(scope(operation: UUID(), gates: [gate])))
        XCTAssertThrowsError(try evidence.requireScope(scope(operation: operation, gates: [])))
        XCTAssertThrowsError(try ClusterControlDependencyEvidence(facts: [fact, fact], now: now, validateSources: {}))
        XCTAssertTrue(try evidence.matches(gate, operation: operation, now: now))
        XCTAssertFalse(try evidence.matches(stopGate, operation: operation, now: now))
        let expired = now.addingTimeInterval(16)
        XCTAssertFalse(try evidence.matches(gate, operation: operation, now: expired))
        XCTAssertThrowsError(try evidence.requireCurrent(now: expired)) {
            XCTAssertEqual($0 as? ClusterDependencyFactError, .staleObservation)
        }
        let clockLead = ClusterDependencyFact(clusterOperationUUID: operation, target: target, sequence: 2, state: .ready,
                                              observedAtMilliseconds: 102_000, resourceUUID: fact.resourceUUID, restartVerified: nil)
        let received = try ClusterControlDependencyEvidence(facts: [clockLead], now: now, validateSources: {})
        XCTAssertFalse(try received.matches(gate, operation: operation, now: expired))
        upstreamActive.withLock { $0 = false }
        XCTAssertThrowsError(try evidence.requireCurrent(now: now)) {
            XCTAssertEqual($0 as? ClusterDependencyFactError, .unauthorizedSource)
        }
    }
}
