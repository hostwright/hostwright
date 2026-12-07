import Foundation
import HostwrightCore
import HostwrightManifest
import HostwrightReconciler
import HostwrightRegistry
@testable import HostwrightState
import Synchronization
import XCTest
@testable import HostwrightCLI

final class ClusterWorkerDelegatedImageTrustTests: XCTestCase {
    func testWorkerRequiresExactDelegatedTrustAndResumesWithoutControlKey() throws {
        try withFixture { fixture in
            let worker = UUID()
            let control = UUID()
            let cluster = UUID()
            let operation = UUID()
            let project = try XCTUnwrap(UUID(uuidString: HostwrightResourceUUID.legacy(kind: "project", identifier: "project-demo")))
            let ca = String(repeating: "b", count: 64)
            try fixture.store.withValidatedConnection {
                try $0.run("""
                    INSERT INTO cluster_membership (singleton, cluster_uuid, node_uuid, control_node_uuid,
                        ca_certificate_sha256, certificate_generation, membership_epoch) VALUES (1, ?, ?, ?, ?, 1, 1)
                    """, bindings: [
                        .text(cluster.uuidString.lowercased()), .text(worker.uuidString.lowercased()),
                        .text(control.uuidString.lowercased()), .text(ca),
                    ])
            }
            try fixture.wait { await fixture.adapter.useAuthoritativeInventory() }
            let authority = try ClusterWorkerAssignmentAuthority(
                clusterUUID: cluster, nodeUUID: worker, controlNodeUUID: control, caSHA256: ca,
                certificateGeneration: 1, membershipEpoch: 1, controlRelease: HostwrightIdentity.version,
                expiresAt: Date().addingTimeInterval(300)
            )
            let keyPath = "/var/empty/hostwright-control-\(UUID()).pub"
            let digest = "sha256:" + String(repeating: "a", count: 64)
            let manifest = try ManifestValidator.validated("""
                version: 3
                project: demo
                imagePolicy: require-digest
                imageTrust:
                  threshold: 1
                  authorities:
                    - id: release
                      type: keyed
                      publicKey: \(keyPath)
                services:
                  web:
                    image: registry.example/api@\(digest)
                    resources:
                      requests: {cpus: 1, memory: 256MiB}
                      limits: {cpus: 1, memory: 256MiB}
                """)
            let material = try ImageTrustPolicyMaterial.binding(
                policy: ManifestImageTrustPolicy.make(from: XCTUnwrap(manifest.imageTrust)), trustedRootSHA256: nil,
                authorityMaterialSHA256: ["release": String(repeating: "b", count: 64)]
            )
            let placements = ClusterPlacementMap(projectUUID: project, replicas: [
                .init(serviceName: "web", replicaIndex: 0, nodeUUID: worker, epoch: 1)
            ])
            let storedMapEncoder = JSONEncoder()
            storedMapEncoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let inputs = try ClusterAssignmentRecoveryInputs(
                canonicalManifest: ManifestCanonicalEncoder.encode(manifest),
                canonicalPlacementMapJSON: String(decoding: storedMapEncoder.encode(placements), as: UTF8.self)
            )
            let offer = try ClusterAssignmentOffer(
                assignmentUUID: UUID(), projectUUID: project, generation: 1, fencingToken: UUID(), inputs: inputs
            )
            func evidence(
                node: UUID = worker, target: String = digest, source: UUID = control, operationID: UUID = operation,
                policy: String = material.policySHA256, outcome: String = "passed", exception: String? = nil
            ) -> ClusterDelegatedImageTrustBundle {
                let verification = ImageTrustVerificationRecord(
                    projectID: "project-demo", serviceName: "web", descriptorDigest: target, policySHA256: policy,
                    evidenceGraphSHA256: String(repeating: "b", count: 64), evidenceDiscoveryID: "recorded-discovery",
                    trustedRootSHA256: lifecycleSHA256(Data()), verifierVersion: "v1", matchedAuthorityIDs: ["release"],
                    threshold: 1, outcome: outcome, exceptionID: exception, operationGroupID: UUID().uuidString.lowercased(),
                    createdAt: ISO8601DateFormatter().string(from: Date())
                )
                return .init(policySHA256: policy, records: [
                    .init(offer: offer, nodeUUID: node, controlNodeUUID: source, clusterOperationUUID: operationID,
                          verification: verification, material: material)
                ])
            }

            let engine = ClusterWorkerLifecyclePlanning(environment: try fixture.localSchedulerEnvironment(nodeID: worker))
            let generations: [UUID: Int64] = [worker: 1]
            let dryRun = fixture.options(command: .up, dryRun: true)
            let journal = ClusterWorkerAssignmentJournal(store: fixture.store)
            let invalid: [ClusterDelegatedImageTrustBundle?] = [
                nil, evidence(node: UUID()), evidence(target: "sha256:" + String(repeating: "c", count: 64)),
                evidence(source: UUID()), evidence(operationID: UUID()), evidence(policy: String(repeating: "d", count: 64)),
                evidence(outcome: "failed"), evidence(exception: "unsigned"),
            ]
            for bundle in invalid {
                XCTAssertThrowsError(try engine.preview(
                    options: dryRun, offer: offer, operationUUID: operation, assignmentGenerations: generations,
                    authority: authority, imageTrust: bundle
                )) { XCTAssertTrue($0 is ClusterDelegatedImageTrustError, "\($0)") }
            }
            XCTAssertNil(try journal.current(project: project))
            XCTAssertTrue(try fixture.adapterSnapshot().mutations.isEmpty)

            let bundle = evidence()
            let plan = try engine.preview(options: dryRun, offer: offer, operationUUID: operation,
                                          assignmentGenerations: generations, authority: authority, imageTrust: bundle)
            XCTAssertFalse(FileManager.default.fileExists(atPath: keyPath))
            XCTAssertEqual(plan.clusterScope?.imageTrustPolicySHA256, material.policySHA256)
            let options = fixture.options(command: .up, dryRun: false, confirmation: plan.planSHA256)
            enum LinkError: Error { case closed }
            let checks = Mutex(0)
            XCTAssertThrowsError(try fixture.wait {
                try await engine.executeOffer(options: options, offer: offer, operationUUID: operation,
                    assignmentGenerations: generations, authority: authority, imageTrust: bundle, requireLiveSession: {
                        if checks.withLock({ $0 += 1; return $0 }) > 1 { throw LinkError.closed }
                    })
            }) { XCTAssertEqual($0 as? LinkError, .closed) }
            let reopened = SQLiteStateStore(configuration: fixture.store.configuration)
            let assignment = try XCTUnwrap(ClusterWorkerAssignmentJournal(store: reopened).current(project: project))
            let scope = try ClusterWorkerImageTrustScope(assignment: assignment, expectedPolicySHA256: bundle.policySHA256)
            try ClusterDelegatedImageTrustRepository(store: reopened).requireVerified(scope: scope, service: "web", descriptorDigest: digest)
            XCTAssertTrue(try fixture.adapterSnapshot().mutations.isEmpty)
            let foreign = evidence(node: UUID())
            XCTAssertThrowsError(try fixture.wait {
                try await engine.executeOffer(options: options, offer: offer, operationUUID: operation,
                    assignmentGenerations: generations, authority: authority, imageTrust: foreign)
            }) { XCTAssertEqual($0 as? ClusterDelegatedImageTrustError, .bindingMismatch) }
            let finished = try fixture.wait {
                try await engine.executeOffer(options: options, offer: offer, operationUUID: operation,
                    assignmentGenerations: generations, authority: authority, imageTrust: bundle)
            }
            XCTAssertEqual(finished.status, .succeeded)
            XCTAssertEqual(try fixture.adapterSnapshot().mutations.filter { $0 == .create }.count, 1)
        }
    }
}
