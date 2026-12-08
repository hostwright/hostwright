import Foundation
import HostwrightManifest
import HostwrightReconciler
@testable import HostwrightCLI
import XCTest

final class ControlGatewayDNSBindingsTests: XCTestCase {
    func testBindingsFollowReadyRemotePlacementsAndWithdraw() throws {
        let project = UUID(), control = UUID(), ready = UUID(), unavailable = UUID(), assignment = UUID()
        let placement = ClusterPlacementMap(projectUUID: project, replicas: [
            .init(serviceName: "web", replicaIndex: 0, nodeUUID: control, epoch: 2),
            .init(serviceName: "web", replicaIndex: 1, nodeUUID: unavailable, epoch: 2),
            .init(serviceName: "web", replicaIndex: 2, nodeUUID: ready, epoch: 2),
        ])
        let readyPlacements = try Set(placement.replicas.filter { $0.nodeUUID != unavailable }.map {
            try XCTUnwrap(UUID(uuidString: $0.placementID(projectUUID: project)))
        })
        let manifest = HostwrightManifest(version: 3, project: "projection", services: [
            .init(name: "web", image: "local/web:latest", publishedPorts: [.init(target: .init(start: 8080, end: 8081))])
        ])
        func projectBindings(_ facts: Set<UUID>) throws -> [(Int, [UUID], UUID?)] {
            try ControlGatewayDNSBindings.make(manifest: manifest, placement: placement, source: control,
                assignment: assignment, ready: facts, address: "192.0.2.1", subnet: "192.0.2.0/24").map {
                ($0.port, $0.clusterTarget?.nodeUUIDs ?? [], $0.clusterTarget?.assignmentUUID)
            }
        }
        let bindings = try projectBindings(readyPlacements)
        XCTAssertEqual(bindings.map { $0.0 }, [8080, 8081])
        XCTAssertTrue(bindings.allSatisfy { $0.1 == [ready] && $0.2 == assignment })
        XCTAssertTrue(try projectBindings([]).isEmpty)
    }
}
