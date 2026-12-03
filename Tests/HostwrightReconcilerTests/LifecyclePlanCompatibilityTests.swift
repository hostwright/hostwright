import Foundation
import HostwrightReconciler
import XCTest

final class LifecyclePlanCompatibilityTests: XCTestCase {
    func testStandaloneHashesMatchV002CanonicalFields() throws {
        let node = try LifecyclePlanNode(
            key: "create-web", action: .create,
            resourceUUID: "00000000-0000-0000-0000-000000000101", resourceGeneration: 1,
            fencingToken: "00000000-0000-0000-0000-000000000102"
        )
        let plan = try LifecyclePlan(
            command: .up, projectID: "project-demo", projectName: "demo",
            projectResourceUUID: "00000000-0000-0000-0000-000000000103", projectGeneration: 1,
            providerID: .appleContainerCLI, providerGeneration: 1,
            manifestSHA256: String(repeating: "a", count: 64), observationSHA256: String(repeating: "b", count: 64),
            capabilitySHA256: String(repeating: "c", count: 64), nodes: [node]
        )
        XCTAssertEqual(node.idempotencyKey, "lifecycle-node:451c0cc2a7921ba67c2a7e9c2ab38edf9756449b239a03423263d69cf2aec4a8")
        XCTAssertEqual(plan.planSHA256, "d58ff453e5a12d507de9f36c56ba46672df9a49edbbf4db9b950f3164e8cd1cc")
        let json = try plan.canonicalJSON()
        XCTAssertFalse(json.contains("clusterScope"))
        XCTAssertFalse(json.contains("clusterPlacement"))
        XCTAssertEqual(try JSONDecoder().decode(LifecyclePlan.self, from: Data(json.utf8)), plan)
    }
}
