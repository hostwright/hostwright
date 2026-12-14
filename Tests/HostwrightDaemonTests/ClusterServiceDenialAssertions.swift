import Foundation
import HostwrightCluster
import HostwrightObservability
import HostwrightReconciler
@testable import HostwrightState
import XCTest
@testable import HostwrightDaemon

extension DaemonClusterReplicaInventoryTests {
    func requireServiceDenials(
        target: ClusterDependencyTarget, binding: ClusterAssignmentBinding, operation: UUID, relaySource: UUID,
        worker: ClusterWorkerAssignmentAuthority, reader: ClusterAssignedReadinessCollection, store: SQLiteStateStore,
        inventoryReads: () -> Int
    ) async throws {
        let unknownProject = UUID()
        let foreignBinding = try ClusterAssignmentBinding(
            assignmentUUID: UUID(), projectUUID: unknownProject, generation: binding.generation,
            fencingToken: binding.fencingToken, manifestSHA256: binding.manifestSHA256,
            placementMapSHA256: binding.placementMapSHA256, nodePlanSHA256: binding.nodePlanSHA256)
        let foreignTarget = try ClusterDependencyTarget(
            projectUUID: unknownProject, nodeUUID: target.nodeUUID, placementID: target.placementID,
            placementEpoch: target.placementEpoch, assignmentGeneration: target.assignmentGeneration)
        let otherNode = try ClusterDependencyTarget(
            projectUUID: target.projectUUID, nodeUUID: UUID(), placementID: target.placementID,
            placementEpoch: target.placementEpoch, assignmentGeneration: target.assignmentGeneration
        )
        let stalePlacement = try ClusterDependencyTarget(
            projectUUID: target.projectUUID, nodeUUID: target.nodeUUID, placementID: target.placementID,
            placementEpoch: target.placementEpoch + 1, assignmentGeneration: target.assignmentGeneration
        )
        let staleBinding = try ClusterAssignmentBinding(
            assignmentUUID: binding.assignmentUUID, projectUUID: target.projectUUID, generation: binding.generation,
            fencingToken: UUID(), manifestSHA256: binding.manifestSHA256,
            placementMapSHA256: binding.placementMapSHA256, nodePlanSHA256: binding.nodePlanSHA256
        )
        let untrustedOperation = UUID()
        func request(
            to destination: ClusterDependencyTarget = target, using scope: ClusterAssignmentBinding = binding,
            origin: UUID = relaySource, operationID: UUID = operation, service: String = "web", port: UInt16 = 8080
        ) throws -> ClusterWorkerServiceStreamRequest {
            try .init(sourceNodeUUID: origin, target: .init(
                targetNodeUUID: destination.nodeUUID, operationUUID: operationID,
                binding: scope, targets: [destination]
            ), serviceName: service, port: port)
        }
        let cases = try [
            (request(origin: UUID()), true),
            (request(service: "db"), true),
            (request(port: 8081), true),
            (request(to: stalePlacement), true),
            (request(to: foreignTarget, using: foreignBinding), false),
            (request(to: otherNode), false),
            (request(operationID: untrustedOperation), false),
            (request(using: staleBinding), false)
        ]
        func denials() throws -> [EventRecord] {
            let reopened = SQLiteStateStore(configuration: store.configuration)
            return try reopened.events.loadAll().filter { $0.type == ClusterEventKind.serviceStreamDenied.rawValue }
        }
        let initialReads = inventoryReads()
        var previous = try denials()
        for (request, verifiedOperation) in cases {
            do {
                _ = try await DaemonClusterWorkerService.open(request, store: store, authority: worker,
                    collector: reader, requireLiveSession: {})
                XCTFail("A request outside the receiving assignment's L4 scope reached the endpoint.")
            } catch let error as ClusterAssignmentStateError {
                XCTAssertTrue(error == .invalidAuthority || error == .staleAssignment)
            } catch ClusterEnrolledLinkError.unauthorizedPeer {
                XCTAssertEqual(request.target.targetNodeUUID, otherNode.nodeUUID)
            }
            XCTAssertEqual(inventoryReads(), initialReads)
            let current = try denials()
            let added = current.filter { !previous.contains($0) }
            XCTAssertEqual(current.count, previous.count + 1)
            XCTAssertEqual(added.count, 1)
            let event = try XCTUnwrap(added.first)
            let decoded = try XCTUnwrap(ClusterEventPayload.decode(event))
            XCTAssertEqual(decoded.nodeUUID, worker.nodeUUID)
            XCTAssertEqual(decoded.clusterOperationUUID == operation, verifiedOperation)
            XCTAssertNotEqual(decoded.clusterOperationUUID, untrustedOperation)
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(event.payloadJSONRedacted.utf8)) as? [String: String])
            XCTAssertEqual(Set(payload.keys), ["clusterOperationUUID", "nodeUUID"])
            previous = current
        }
    }
}
