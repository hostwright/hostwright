import Foundation
import HostwrightCluster
import HostwrightControlPlane
import HostwrightManifest
import HostwrightReconciler
import HostwrightRegistry
import HostwrightState
import XCTest
@testable import HostwrightDaemon

final class DaemonClusterDelegatedImageTrustTests: XCTestCase {
    func testConfirmedReplayDeliversOriginalDelegationOverTheEnrolledLink() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-delegated-image-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let controlStore = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        let workerStore = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        try controlStore.migrate()
        try workerStore.migrate()
        let worker = try MeasuredWorkerLink(controlStore: controlStore)
        let node = worker.workerID
        let control = worker.authority.controlNodeUUID
        let project = UUID()
        let operation = UUID()
        let digest = "sha256:" + String(repeating: "a", count: 64)
        let nodePlan = String(repeating: "c", count: 64)
        let missingKey = root.appendingPathComponent("absent-control-key.pub").path
        let manifest = try ManifestValidator.validated("""
            version: 3
            project: gateway
            imagePolicy: require-digest
            imageTrust:
              threshold: 1
              authorities:
                - id: release
                  type: keyed
                  publicKey: \(missingKey)
            services:
              api:
                image: registry.example/app@\(digest)
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
            """)
        let placement = ClusterPlacementMap(projectUUID: project, replicas: [
            .init(serviceName: "api", replicaIndex: 0, nodeUUID: node, epoch: 1)
        ])
        let inputs = try ClusterAssignmentRecoveryInputs(
            canonicalManifest: ManifestCanonicalEncoder.encode(manifest),
            canonicalPlacementMapJSON: String(decoding: ControlPlaneCanonicalJSON.encode(placement), as: UTF8.self)
        )
        let offer = try ClusterAssignmentOffer(
            assignmentUUID: UUID(), projectUUID: project, generation: 1, fencingToken: UUID(), inputs: inputs
        )
        let policy = try ManifestImageTrustPolicy.make(from: XCTUnwrap(manifest.imageTrust))
        let material = try ImageTrustPolicyMaterial.binding(
            policy: policy, trustedRootSHA256: nil, authorityMaterialSHA256: ["release": String(repeating: "b", count: 64)]
        )
        let verification = ImageTrustVerificationRecord(
            projectID: "project-gateway", serviceName: "api", descriptorDigest: digest, policySHA256: material.policySHA256,
            evidenceGraphSHA256: String(repeating: "a", count: 64), evidenceDiscoveryID: "discovery",
            trustedRootSHA256: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
            verifierVersion: "v1", matchedAuthorityIDs: ["release"], threshold: 1, outcome: "passed",
            operationGroupID: UUID().uuidString.lowercased(), createdAt: ISO8601DateFormatter().string(from: Date())
        )
        let bundle = ClusterDelegatedImageTrustBundle(policySHA256: material.policySHA256, records: [
            .init(offer: offer, nodeUUID: node, controlNodeUUID: control, clusterOperationUUID: operation,
                  verification: verification, material: material)
        ])
        let links = DaemonClusterControlLinks()
        let repository = ClusterWorkerRemovalRepository(store: controlStore)
        let dispatch = DaemonClusterWorkerLifecycleDispatch(repository: repository, links: links, imageTrustStore: controlStore)
        let commitment = try ClusterPlanCommitment(nodePlans: [
            .init(nodeUUID: node, assignmentGeneration: 1, nodePlanSHA256: nodePlan)
        ])
        XCTAssertFalse(FileManager.default.fileExists(atPath: missingKey))
        let preview = try dispatch.restore(
            offers: [node: offer], operationUUID: operation, timeoutSeconds: 30, parallelism: 1,
            nodePlans: commitment.nodePlans, expectedClusterSHA256: commitment.clusterPlanSHA256, authority: worker.authority,
            delegatedImageTrust: [node.uuidString.lowercased(): bundle]
        )
        try await worker.withSession(workerStore: workerStore, executeSlice: { request, confirmation, handoff, requireLive in
            try requireLive()
            XCTAssertEqual(handoff.nodeID, ClusterNodeID(uuid: control))
            XCTAssertEqual(request.offer, offer)
            XCTAssertEqual(request.imageTrust, bundle)
            XCTAssertEqual(request.operationUUID, operation)
            XCTAssertEqual(confirmation, nodePlan)
            return .init(status: .succeeded, operationUUID: operation, nodePlanSHA256: confirmation)
        }) { session, _ in
            try links.register(.init(
                target: .init(nodeUUID: node, address: "127.0.0.1:4431", serverSHA256: session.worker.certificateSHA256),
                authority: worker.authority, session: session
            ), repository: repository)
            let outcomes = try await dispatch.execute(preview, confirmation: commitment.clusterPlanSHA256)
            XCTAssertEqual(outcomes.first?.result?.status, .succeeded)
        }
    }
}
