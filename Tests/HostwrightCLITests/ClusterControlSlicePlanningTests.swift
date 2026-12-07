import Foundation
@testable import HostwrightCLI
import HostwrightControlPlane
import HostwrightManifest
import HostwrightReconciler
import HostwrightState
import XCTest

final class ClusterControlSlicePlanningTests: XCTestCase {
    func testMixedPreviewCompilesOnlyTheControlSliceAndResolvesItsRelativeBind() throws {
        try withFixture { fixture in
            let identity = try ClusterControlIdentityRepository(store: fixture.store).initialize(
                productVersion: "0.0.3", hasPersistedCredentials: { false }, recover: { _, _ in nil }
            ) { cluster, node in
                try ClusterControlCertificate(clusterUUID: cluster, nodeUUID: node, generation: 1, authorityDER: Data([1, 2, 3]))
            }
            let membership = ClusterWorkerRemovalRepository(store: fixture.store)
            let authority = try XCTUnwrap(membership.controlAuthority())
            let project = UUID()
            let remoteNode = UUID()
            let placement = ClusterPlacementMap(projectUUID: project, replicas: [
                .init(serviceName: "local", replicaIndex: 0, nodeUUID: identity.controlNodeUUID, epoch: 1),
                .init(serviceName: "remote", replicaIndex: 0, nodeUUID: remoteNode, epoch: 1),
            ])
            let manifest = try ManifestCanonicalEncoder.encode(ManifestValidator.validated("""
                version: 3
                project: demo
                services:
                  local:
                    image: registry.example/api@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
                    resources:
                      requests: {cpus: 1, memory: 256MiB}
                      limits: {cpus: 1, memory: 256MiB}
                    volumes:
                      - type: bind
                        source: ./data
                        target: /data
                  remote:
                    image: registry.example/api@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
                    resources:
                      requests: {cpus: 1, memory: 256MiB}
                      limits: {cpus: 1, memory: 256MiB}
                """))
            let input = try ClusterAssignmentRecoveryInputs(
                canonicalManifest: manifest, canonicalPlacementMapJSON: String(decoding: try ControlPlaneCanonicalJSON.encode(placement), as: UTF8.self)
            )
            let offer = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: project, generation: 1, fencingToken: UUID(), inputs: input)
            let operation = UUID()
            let directory = fixture.directory.appendingPathComponent("manifest-root", isDirectory: true)
            let data = directory.appendingPathComponent("data", isDirectory: true)
            try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
            let options = LifecycleCLIOptions(
                command: .up, manifestPath: directory.appendingPathComponent("hostwright.yaml").path,
                stateDatabasePath: fixture.databasePath, dryRun: true, runtimeProvider: .appleCLI
            )
            let planner = ClusterWorkerLifecyclePlanning(environment: fixture.environment)
            let generations: [UUID: Int64] = [identity.controlNodeUUID: 1, remoteNode: 1]
            let plan = try planner.previewControlUp(
                options: options, offer: offer, operationUUID: operation, assignmentGenerations: generations, authority: authority
            )
            XCTAssertEqual(plan.clusterScope?.operationUUID, operation)
            XCTAssertEqual(plan.clusterScope?.nodeUUID, identity.controlNodeUUID)
            XCTAssertEqual(plan.clusterScope?.fencingToken, offer.fencingToken)
            let creates = plan.nodes.filter { $0.action == .create }
            XCTAssertEqual(creates.count, 1)
            let create = try XCTUnwrap(creates.first)
            let desired = try LifecycleRevisionCodec.decodeRedactedDesiredJSON(create.desiredSpecificationJSONRedacted)
            XCTAssertEqual(desired.logicalServiceName, "local")
            XCTAssertEqual(desired.mounts.first?.source, data.path)
            XCTAssertNil(try ClusterInitialUpJournal(store: fixture.store).load(project: project))
            XCTAssertTrue(try fixture.adapterSnapshot().mutations.isEmpty)
        }
    }
}
