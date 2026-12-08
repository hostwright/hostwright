import Foundation
import HostwrightControlPlane
import HostwrightState
import XCTest
@testable import HostwrightCluster

final class ClusterListenerCanonicalRequestTests: XCTestCase {
    func testServiceRelayUsesCanonicalBoundedRequestAndReply() throws {
        let request = ClusterServiceRelayWire.Request(requestUUID: UUID(), projectUUID: UUID(), operationUUID: UUID(),
            sourceAssignmentUUID: UUID(), destinationNodeUUID: UUID(), placementID: UUID(),
            service: "demo", port: 8080, release: "v0.0.3")
        let reply = ClusterServiceRelayWire.Reply(requestUUID: request.requestUUID, requestDigest: Data(repeating: 1, count: 32),
            operationUUID: request.operationUUID)
        try assertCanonical(request, maximumBytes: ClusterServiceRelayWire.maximumOpenBytes,
            decode: ClusterServiceRelayWire.Request.decode)
        try assertCanonical(reply, maximumBytes: ClusterServiceRelayWire.maximumReplyBytes,
            decode: ClusterServiceRelayWire.Reply.decode, invalid: .unauthorizedPeer)
    }

    func testGenerationAndImageRequestsUseTheirCanonicalBoundaries() throws {
        let node = UUID()
        let generation = ClusterWorkerGenerationRequest(targetNodeUUID: node, projectUUID: UUID(), clusterOperationUUID: UUID())
        try assertCanonical(generation, maximumBytes: 2_048, decode: ClusterWorkerGenerationWire.decodeRequest)
        let image = try ClusterWorkerImagePullRequest(nodeUUID: node, reference: "registry.example/test@sha256:" + String(repeating: "a", count: 64),
                                                      platform: "linux/arm64", provider: .automatic)
        try assertCanonical(image, maximumBytes: 8_192, decode: ClusterWorkerImagePullWire.decodeRequest)
    }

    func testOperatorReadsUseTheirLiveCanonicalBoundaries() throws {
        let node = UUID()
        let project = UUID()
        let digest = String(repeating: "a", count: 64)
        let binding = try ClusterAssignmentBinding(assignmentUUID: UUID(), projectUUID: project, generation: 2, fencingToken: UUID(),
            manifestSHA256: digest, placementMapSHA256: digest, nodePlanSHA256: digest)
        let target = try ClusterDependencyTarget(projectUUID: project, nodeUUID: node, placementID: UUID(),
            placementEpoch: 1, assignmentGeneration: binding.generation)
        let request = ClusterWorkerReadinessCollection(targetNodeUUID: node, operationUUID: UUID(), binding: binding, targets: [target])
        try assertCanonical(ClusterWorkerEventsQuery(targetNodeUUID: node, after: nil), maximumBytes: 4_096,
                            decode: ClusterWorkerEventsWire.decodeRequest)
        try assertCanonical(request, maximumBytes: 65_536, decode: ClusterWorkerReplicaObservationWire.decodeRequest)
        let query = ClusterWorkerReplicaLogsQuery(target: request, lineLimit: 10)
        try assertCanonical(query, maximumBytes: 4_096, decode: ClusterWorkerReplicaLogsWire.decodeRequest)

        let observation = ClusterReplicaObservation(target: target, observation: nil, unavailableAtMilliseconds: 1)
        let status = ClusterWorkerReplicaObservationWire.Reply(
            requestUUID: request.requestUUID, clusterOperationUUID: request.operationUUID, samples: [observation]
        )
        try assertCanonical(status, maximumBytes: 65_536, decode: ClusterWorkerReplicaObservationWire.decodeReply)
        XCTAssertNoThrow(try status.validate(for: request))

        let logs = ClusterWorkerReplicaLogsWire.Envelope(
            requestUUID: request.requestUUID, clusterOperationUUID: request.operationUUID, read: .exactRedactionUnavailable
        )
        try assertCanonical(logs, maximumBytes: ClusterReplicaLogTail.maximumTextBytes * 6 + 4_096,
                            decode: ClusterWorkerReplicaLogsWire.decodeReply)
        XCTAssertNoThrow(try logs.validate(for: query))
    }

    func testReadinessCollectionNeedsUniquePlacementIdentities() throws {
        let node = UUID()
        let placement = UUID()
        let digest = String(repeating: "c", count: 64)
        let binding = try ClusterAssignmentBinding(assignmentUUID: UUID(), projectUUID: UUID(), generation: 2, fencingToken: UUID(),
                                                   manifestSHA256: digest, placementMapSHA256: digest, nodePlanSHA256: digest)
        func target(_ id: UUID, epoch: Int64) throws -> ClusterDependencyTarget {
            try ClusterDependencyTarget(projectUUID: binding.projectUUID, nodeUUID: node, placementID: id,
                                        placementEpoch: epoch, assignmentGeneration: binding.generation)
        }
        let request = try ClusterWorkerReadinessCollection(targetNodeUUID: node, operationUUID: UUID(), binding: binding,
                                                           targets: [target(placement, epoch: 1), target(UUID(), epoch: 2)])
        try assertCanonical(request, maximumBytes: 262_144, decode: ClusterWorkerReadinessCollectionWire.decodeRequest)
        let repeated = try ClusterWorkerReadinessCollection(targetNodeUUID: node, operationUUID: UUID(), binding: binding,
                                                            targets: [target(placement, epoch: 1), target(placement, epoch: 2)])
        XCTAssertThrowsError(try ClusterWorkerReadinessCollectionWire.decodeRequest(ControlPlaneCanonicalJSON.encode(repeated))) {
            XCTAssertEqual($0 as? ClusterEnrolledLinkError, .invalidHandshake)
        }
    }

    func testReadinessDeliveryRejectsConflictingPlacementIdentities() throws {
        let project = UUID()
        let receiver = UUID()
        let operation = UUID()
        let digest = String(repeating: "b", count: 64)
        let binding = try ClusterAssignmentBinding(assignmentUUID: UUID(), projectUUID: project, generation: 2, fencingToken: UUID(),
                                                   manifestSHA256: digest, placementMapSHA256: digest, nodePlanSHA256: digest)
        let source = try ClusterDependencyTarget(projectUUID: project, nodeUUID: UUID(), placementID: UUID(),
                                                  placementEpoch: 1, assignmentGeneration: 1)
        let fact = ClusterDependencyFact(clusterOperationUUID: operation, target: source, sequence: 1, state: .ready,
                                         observedAtMilliseconds: 1, resourceUUID: UUID(), restartVerified: nil)
        let delivery = ClusterWorkerReadinessDelivery(targetNodeUUID: receiver, operationUUID: operation, binding: binding, facts: [fact])
        try assertCanonical(delivery, maximumBytes: 262_144, decode: ClusterWorkerReadinessWire.decodeRequest)
        let replacedSource = try ClusterDependencyTarget(projectUUID: project, nodeUUID: source.nodeUUID, placementID: source.placementID,
                                                          placementEpoch: 2, assignmentGeneration: 1)
        let repeated = ClusterDependencyFact(clusterOperationUUID: operation, target: replacedSource, sequence: 2, state: .ready,
                                             observedAtMilliseconds: 2, resourceUUID: fact.resourceUUID, restartVerified: nil)
        let conflicting = ClusterWorkerReadinessDelivery(targetNodeUUID: receiver, operationUUID: operation, binding: binding, facts: [fact, repeated])
        XCTAssertThrowsError(try ClusterWorkerReadinessWire.decodeRequest(ControlPlaneCanonicalJSON.encode(conflicting))) {
            XCTAssertEqual($0 as? ClusterEnrolledLinkError, .invalidHandshake)
        }
    }

    func testGatewayReadinessReceiptBindsTheRequestAndClusterOperation() throws {
        let node = UUID()
        let operation = UUID()
        let digest = String(repeating: "a", count: 64)
        let binding = try ClusterAssignmentBinding(assignmentUUID: UUID(), projectUUID: UUID(), generation: 1,
            fencingToken: UUID(), manifestSHA256: digest, placementMapSHA256: digest, nodePlanSHA256: digest)
        let update = ClusterGatewayReadinessUpdate(targetNodeUUID: node, operationUUID: operation, binding: binding,
            sequence: 1, validForMilliseconds: 1_000, placements: [])
        let receipt = ClusterGatewayReadinessWire.Receipt(update)
        XCTAssertEqual(receipt.clusterOperationUUID, operation)
        XCTAssertEqual(receipt.requestUUID, update.requestUUID)
        try assertCanonical(receipt, maximumBytes: 128, decode: ClusterGatewayReadinessWire.decodeReceipt)
        XCTAssertThrowsError(try ClusterGatewayReadinessWire.decodeReceipt(Data(update.requestUUID.uuidString.utf8)))

        let canonical = try ControlPlaneCanonicalJSON.encode(receipt)
        let mismatched = String(decoding: canonical, as: UTF8.self).replacingOccurrences(
            of: operation.uuidString, with: UUID().uuidString
        )
        let wrongOperation = try ClusterGatewayReadinessWire.decodeReceipt(Data(mismatched.utf8))
        XCTAssertEqual(wrongOperation.requestUUID, receipt.requestUUID)
        XCTAssertNotEqual(wrongOperation, receipt)
    }

    func testAssignmentPlanningExecutionAndRolloutHaveDistinctRequestContracts() throws {
        let node = UUID()
        let project = UUID()
        let operation = UUID()
        let digest = String(repeating: "a", count: 64)
        let binding = try ClusterAssignmentBinding(assignmentUUID: UUID(), projectUUID: project, generation: 1, fencingToken: UUID(),
                                                   manifestSHA256: digest, placementMapSHA256: digest, nodePlanSHA256: digest)
        let slice = try ClusterWorkerPlanSliceRequest(targetNodeUUID: node, operationUUID: operation, binding: binding, command: .up,
                                                      timeoutSeconds: 30, parallelism: 1, assignmentGenerations: [node: 1])
        try assertCanonical(slice, maximumBytes: 65_536) { try ClusterWorkerPlanSliceWire.decodeRequest($0, isOffer: false) }
        XCTAssertThrowsError(try ClusterWorkerPlanSliceWire.decodeRequest(ControlPlaneCanonicalJSON.encode(slice), isOffer: true))

        let execution = ClusterWorkerExecuteSliceWire.Request(slice: slice, confirmation: digest)
        try assertCanonical(execution, maximumBytes: ClusterLinkFrame.maximumPayloadBytes, decode: ClusterWorkerExecuteSliceWire.decodeRequest)
        let mismatched = ClusterWorkerExecuteSliceWire.Request(slice: slice, confirmation: String(repeating: "b", count: 64))
        XCTAssertThrowsError(try ClusterWorkerExecuteSliceWire.decodeRequest(ControlPlaneCanonicalJSON.encode(mismatched)))

        let target = try ClusterDependencyTarget(projectUUID: project, nodeUUID: node, placementID: UUID(),
                                                  placementEpoch: 1, assignmentGeneration: binding.generation)
        let observed = ClusterDependencyFact(clusterOperationUUID: operation, target: target, sequence: 1, state: .ready,
                                            observedAtMilliseconds: 1, resourceUUID: UUID(), restartVerified: nil)
        let rollout = try ClusterWorkerRollingUpdatePlanRequest(binding: binding, observation: observed, canonicalManifest: "{}")
        try assertCanonical(rollout, maximumBytes: ClusterLinkFrame.maximumPayloadBytes, decode: ClusterWorkerRollingUpdatePlanWire.decodeRequest)
    }

    private func assertCanonical<Value: Codable>(
        _ value: Value, maximumBytes: Int, decode: (Data) throws -> Value, invalid: ClusterEnrolledLinkError = .invalidHandshake,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let canonical = try ControlPlaneCanonicalJSON.encode(value)
        XCTAssertEqual(try ControlPlaneCanonicalJSON.encode(decode(canonical)), canonical, file: file, line: line)
        XCTAssertThrowsError(try decode(Data()), file: file, line: line)
        XCTAssertThrowsError(try decode(Data(canonical.dropLast())), file: file, line: line)
        XCTAssertThrowsError(try decode(canonical + Data([32])), file: file, line: line)
        let oversized = canonical + Data(repeating: 32, count: maximumBytes - canonical.count + 1)
        XCTAssertThrowsError(try decode(oversized), file: file, line: line) {
            XCTAssertEqual($0 as? ClusterEnrolledLinkError, invalid, file: file, line: line)
        }
    }
}
