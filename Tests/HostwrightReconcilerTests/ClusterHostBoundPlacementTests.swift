import Foundation
import HostwrightManifest
import HostwrightReconciler
import HostwrightScheduler
import XCTest

final class ClusterHostBoundPlacementTests: XCTestCase {
    func testSchedulerPinsOnlyHostBoundReplicasAndExplainsEveryRejectedFeature() throws {
        let controlID = UUID()
        let workerID = UUID()
        let manifest = try manifest()
        let requirements = try ManifestSchedulerAdmissionBridge.map(
            manifest: manifest, subjectID: "owner", controlHostNodeID: controlID
        )
        let bound = try XCTUnwrap(requirements.first { $0.serviceName == "bound" })
        let portable = try XCTUnwrap(requirements.first { $0.serviceName == "portable" })
        XCTAssertEqual(bound.workload.requirements.controlHostNodeID, controlID)
        XCTAssertNil(portable.workload.requirements.controlHostNodeID)

        let control = try node(id: controlID)
        let worker = try node(id: workerID, capabilities: SchedulerControlHostFeature.allCases.map(\.rawValue))
        let input = try SchedulerEngineInput(pendingWorkloads: requirements.map(\.workload), nodes: [worker, control])
        let restored = try JSONDecoder().decode(SchedulerEngineInput.self, from: JSONEncoder().encode(input))
        XCTAssertEqual(input.inputDigest, restored.inputDigest)
        let decisions = try SchedulerEngine().plan(restored).decisions
        XCTAssertEqual(decisions.first { $0.workloadID == bound.workloadID }?.nodeID, controlID)

        let workerOnly = try SchedulerEngineInput(pendingWorkloads: requirements.map(\.workload), nodes: [worker])
        let workerDecisions = try SchedulerEngine().plan(workerOnly).decisions
        let rejected = try XCTUnwrap(workerDecisions.first { $0.workloadID == bound.workloadID })
        XCTAssertNil(rejected.nodeID)
        XCTAssertEqual(Set(rejected.filterFailures.map(\.message)), Set(SchedulerControlHostFeature.allCases.map(\.description)))
        XCTAssertEqual(workerDecisions.first { $0.workloadID == portable.workloadID }?.nodeID, workerID)

        let localRequirements = try ManifestSchedulerAdmissionBridge.map(manifest: manifest, subjectID: "owner")
        XCTAssertTrue(localRequirements.allSatisfy { $0.workload.requirements.requiredCapabilities.isEmpty })
        let rebound = try ManifestSchedulerAdmissionBridge.map(
            manifest: manifest, subjectID: "owner", controlHostNodeID: workerID
        )
        let reboundInput = try SchedulerEngineInput(pendingWorkloads: rebound.map(\.workload), nodes: [worker, control])
        XCTAssertNotEqual(reboundInput.inputDigest, input.inputDigest)
    }

    func testWorkerRevalidatesFileSecretsAndHostAccessDuringPlacementReplay() throws {
        let manifest = try manifest()
        let control = UUID()
        let worker = UUID()
        let placements = ClusterPlacementMap(projectUUID: UUID(), replicas: [
            ClusterReplicaPlacement(serviceName: "bound", replicaIndex: 0, nodeUUID: worker, epoch: 1),
            ClusterReplicaPlacement(serviceName: "portable", replicaIndex: 0, nodeUUID: control, epoch: 1)
        ])
        XCTAssertThrowsError(try ManifestRuntimeMapper.mapClusterSlice(
            manifest, placements: placements, nodeUUID: worker, controlNodeUUID: control
        )) {
            XCTAssertEqual($0 as? ClusterPlacementError, .controlHostRequired(
                serviceName: "bound", capabilities: SchedulerControlHostFeature.allCases.map(\.rawValue)
            ))
        }
    }

    private func node(id: UUID, capabilities: [String] = []) throws -> SchedulerNode {
        try SchedulerNode(snapshot: NodePlacementSnapshot(
            nodeID: id, capacity: ResourceVector(["cpu": 4, "memory": 4_294_967_296]), allocation: .zero,
            architecture: "arm64", runtime: "linux-vm", provider: "apple", capabilities: capabilities
        ))
    }

    private func manifest() throws -> HostwrightManifest {
        let digest = String(repeating: "a", count: 64)
        return try ManifestValidator.validated(
            """
            version: 3
            project: host-placement
            imagePolicy: require-digest
            imageTrust:
              threshold: 1
              authorities:
                - id: signer
                  type: keyed
                  publicKey: /var/db/hostwright/release.pub
            networks:
              guarded: {}
            services:
              bound:
                image: ghcr.io/example/api@sha256:\(digest)
                resources:
                  requests: {cpus: 1, memory: 512MiB}
                  limits: {cpus: 1, memory: 512MiB}
                volumes:
                  - type: bind
                    source: ./data
                    target: /data
                networks: [guarded]
                hostAccess:
                  - hostname: api.hostwright.internal
                    protocol: tcp
                    addressClass: loopback
                    port: 8080
                secretEnv:
                  ENV: "env-file:///var/db/hostwright/project.env#VALUE"
                  FILE: local-file:///var/db/hostwright/secret
              portable:
                image: ghcr.io/example/api@sha256:\(digest)
                resources:
                  requests: {cpus: 1, memory: 512MiB}
                  limits: {cpus: 1, memory: 512MiB}
                secretEnv:
                  KEYCHAIN: keychain://hostwright.api/api-token
            """
        )
    }
}
