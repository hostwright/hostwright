import Foundation
import HostwrightReconciler
import HostwrightRuntime
import HostwrightState
import XCTest

@testable import HostwrightCLI

final class ClusterWorkerRunSpecificationTests: XCTestCase {
    func testRunSpecificationUsesTheAcceptedServiceAndImage() throws {
        let project = UUID()
        let worker = UUID()
        let manifest = """
        version: 3
        project: demo
        services:
          api:
            image: local/demo:latest
            command: [/bin/true]
            resources:
              requests: {cpus: 1, memory: 512MiB}
              limits: {cpus: 1, memory: 512MiB}
        """
        let inputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: manifest,
            canonicalPlacementMapJSON: "{\"projectUUID\":\"\(project.uuidString)\",\"replicas\":[{\"epoch\":1,\"nodeUUID\":\"\(worker.uuidString)\",\"replicaIndex\":0,\"serviceName\":\"api\"}]}")
        let binding = try ClusterAssignmentBinding(assignmentUUID: UUID(), projectUUID: project, generation: 1, fencingToken: UUID(),
            manifestSHA256: inputs.manifestSHA256, placementMapSHA256: inputs.placementMapSHA256, nodePlanSHA256: String(repeating: "a", count: 64))
        let assignment = ClusterAcceptedAssignment(binding: binding, inputs: inputs, nodeUUID: worker, controlNodeUUID: UUID(), clusterOperationUUID: UUID())
        let operation = UUID()
        let identity = ClusterWorkerRunIntent.identity(operationUUID: operation, projectName: "demo", serviceName: "api")
        let store = SQLiteStateStore(path: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path)
        let accepted = try imageLock("demo", node: worker)
        let service = try ClusterWorkerRunSpecification.service(identity: identity, projectUUID: project.uuidString.lowercased(),
            assignment: assignment, image: accepted, store: store)
        XCTAssertEqual(service.identity, identity)
        XCTAssertEqual(service.command, ["/bin/true"])
        XCTAssertEqual(service.image, accepted.resolvedReference)
        let prior = try LifecyclePlan(command: .up, projectID: "project-demo", projectName: "demo",
            projectResourceUUID: project.uuidString.lowercased(), projectGeneration: 1, providerID: .appleContainerization,
            providerGeneration: 1, manifestSHA256: inputs.manifestSHA256, observationSHA256: binding.placementMapSHA256,
            capabilitySHA256: accepted.capabilitySHA256, nodes: [])
        let plan = try ClusterWorkerRunPlanner.makePlan(operation: operation, assignment: assignment, prior: prior,
            service: service, timeoutSeconds: 23)
        XCTAssertEqual(plan.clusterScope?.nodeUUID, worker)
        XCTAssertEqual(plan.clusterScope?.operationUUID, operation)
        XCTAssertEqual(plan.nodes.map(\.action), [.create, .start])
        XCTAssertEqual(Set(plan.nodes.map(\.resourceUUID)), [ClusterWorkerRunIntent.resourceUUID(operationUUID: operation)])
        XCTAssertEqual(plan.nodes.last?.postconditions.first?.expectedValue, "exited")
        let regenerated = try ClusterWorkerRunPlanner.makePlan(operation: operation, assignment: assignment, prior: prior,
            service: service, timeoutSeconds: 23)
        XCTAssertEqual(regenerated.planSHA256, plan.planSHA256)
        let longer = try ClusterWorkerRunPlanner.makePlan(operation: operation, assignment: assignment, prior: prior,
            service: service, timeoutSeconds: 24)
        XCTAssertNotEqual(longer.planSHA256, plan.planSHA256)
        XCTAssertNoThrow(try ClusterControlRunPlan.requirePlanDigest(plan.canonicalJSON(), digest: plan.planSHA256))
        XCTAssertThrowsError(try ClusterControlRunPlan.requirePlanDigest(longer.canonicalJSON(), digest: plan.planSHA256))
        XCTAssertThrowsError(try ClusterWorkerRunSpecification.service(identity: identity, projectUUID: project.uuidString.lowercased(),
            assignment: assignment, image: imageLock("other", node: worker), store: store)) {
            XCTAssertEqual($0 as? ClusterAssignmentStateError, .invalidBinding)
        }
    }

    private func imageLock(_ name: String, node: UUID) throws -> RuntimeImageDigestLock {
        let digest = "sha256:" + String(repeating: "d", count: 64)
        return try RuntimeImageDigestLock(requestedReference: "local/\(name):latest", resolvedReference: "local/\(name)@\(digest)",
            descriptorDigest: digest, variantDigest: "sha256:" + String(repeating: "e", count: 64),
            operatingSystem: "linux", architecture: "arm64", providerID: .appleContainerization,
            capabilitySHA256: String(repeating: "f", count: 64), nodeUUID: node)
    }
}
