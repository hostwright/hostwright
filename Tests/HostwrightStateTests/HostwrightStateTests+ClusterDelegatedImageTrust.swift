import Foundation
import HostwrightManifest
import HostwrightRegistry
import HostwrightState
import XCTest

extension HostwrightStateTests {
    func testClusterDelegatedImageTrustSurvivesReopenWithoutReadingControlTrustFiles() throws {
        try withTemporaryStore { store, database in
            let fixture = try DelegatedImageFixture()
            try fixture.worker.prepare(store)
            let scope = try ClusterWorkerImageTrustScope(assignment: fixture.worker.assignment)
            let repository = ClusterDelegatedImageTrustRepository(store: store)
            XCTAssertThrowsError(try repository.requireVerified(scope: scope, service: "app", descriptorDigest: fixture.digest, now: fixture.worker.time())) {
                XCTAssertEqual($0 as? ClusterDelegatedImageTrustError, .insufficientEvidence)
            }
            let record = fixture.record()
            try repository.receiveFromControl([record, record], scope: scope, now: fixture.worker.time())

            let reopened = ClusterDelegatedImageTrustRepository(store: SQLiteStateStore(path: database.path))
            try reopened.requireVerified(scope: scope, service: "app", descriptorDigest: fixture.digest, now: fixture.worker.time())
            XCTAssertThrowsError(try reopened.requireVerified(
                scope: scope, service: "app", descriptorDigest: "sha256:" + String(repeating: "b", count: 64), now: fixture.worker.time()
            )) { XCTAssertEqual($0 as? ClusterDelegatedImageTrustError, .insufficientEvidence) }
            XCTAssertThrowsError(try reopened.requireVerified(
                scope: scope, service: "db", descriptorDigest: fixture.digest, now: fixture.worker.time()
            )) { XCTAssertEqual($0 as? ClusterDelegatedImageTrustError, .bindingMismatch) }
            XCTAssertThrowsError(try reopened.requireVerified(
                scope: scope, service: "app", descriptorDigest: fixture.digest, now: fixture.worker.time(60_000)
            )) { XCTAssertEqual($0 as? ClusterDelegatedImageTrustError, .insufficientEvidence) }
        }
    }

    func testClusterDelegatedImageTrustRejectsReplayAndStaleAssignmentAtomically() throws {
        try withTemporaryStore { store, _ in
            let fixture = try DelegatedImageFixture()
            try fixture.worker.prepare(store)
            let scope = try ClusterWorkerImageTrustScope(assignment: fixture.worker.assignment)
            let repository = ClusterDelegatedImageTrustRepository(store: store)
            let valid = fixture.record()
            let wrongBindings = [
                fixture.record(node: UUID()), fixture.record(control: UUID()), fixture.record(operation: UUID()),
                fixture.record(service: "queue")
            ]
            for record in wrongBindings {
                XCTAssertThrowsError(try repository.receiveFromControl([valid, record], scope: scope, now: fixture.worker.time())) {
                    XCTAssertEqual($0 as? ClusterDelegatedImageTrustError, .bindingMismatch)
                }
            }
            let invalidEvidence = [
                fixture.record(policySHA256: String(repeating: "0", count: 64)),
                fixture.record(exception: "unsigned-image-approval"), fixture.record(outcome: "failed")
            ]
            for record in invalidEvidence {
                XCTAssertThrowsError(try repository.receiveFromControl([valid, record], scope: scope, now: fixture.worker.time())) {
                    XCTAssertEqual($0 as? ClusterDelegatedImageTrustError, .insufficientEvidence)
                }
            }
            XCTAssertThrowsError(try repository.receiveFromControl(
                [valid, fixture.record(evidenceGraphDigit: "b")], scope: scope, now: fixture.worker.time()
            )) { XCTAssertEqual($0 as? ClusterDelegatedImageTrustError, .conflictingReplay) }
            XCTAssertThrowsError(try repository.requireVerified(scope: scope, service: "app", descriptorDigest: fixture.digest, now: fixture.worker.time())) {
                XCTAssertEqual($0 as? ClusterDelegatedImageTrustError, .insufficientEvidence)
            }

            try repository.receiveFromControl([valid], scope: scope, now: fixture.worker.time())
            try fixture.worker.persist(fixture.worker.successor(), store: store)
            XCTAssertThrowsError(try repository.requireVerified(scope: scope, service: "app", descriptorDigest: fixture.digest, now: fixture.worker.time())) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
            }
        }
    }
}

private struct DelegatedImageFixture {
    let digest = "sha256:" + String(repeating: "a", count: 64)
    let worker: DependencyFactsFixture
    let material: ImageTrustPolicyMaterial

    init() throws {
        let nonlocalKey = "/var/empty/hostwright-control-key-\(UUID().uuidString).pub"
        let formatter = ISO8601DateFormatter()
        let revokedAt = formatter.string(from: Date(timeIntervalSince1970: 1_800_000_030))
        let yaml = """
            version: 3
            project: example
            imagePolicy: require-digest
            imageTrust:
              threshold: 1
              authorities:
                - id: release
                  type: keyed
                  publicKey: \(nonlocalKey)
                  revokedAt: "\(revokedAt)"
            services:
              app:
                image: ghcr.io/example/app@\(digest)
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
              db:
                image: ghcr.io/example/db@\(digest)
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
              queue:
                image: ghcr.io/example/queue@\(digest)
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
            """
        worker = try DependencyFactsFixture(manifest: yaml)
        let manifest = try ManifestValidator.validated(yaml)
        let policy = try ManifestImageTrustPolicy.make(from: XCTUnwrap(manifest.imageTrust))
        XCTAssertFalse(FileManager.default.fileExists(atPath: nonlocalKey))
        material = try ImageTrustPolicyMaterial.binding(
            policy: policy, trustedRootSHA256: nil, authorityMaterialSHA256: ["release": String(repeating: "b", count: 64)]
        )
    }

    func record(
        node: UUID? = nil, control: UUID? = nil, operation: UUID? = nil, service: String = "app",
        policySHA256: String? = nil, exception: String? = nil, outcome: String = "passed", evidenceGraphDigit: String = "a"
    ) -> ClusterDelegatedImageTrust {
        let assignment = worker.assignment
        return ClusterDelegatedImageTrust(
            assignment: assignment.binding,
            nodeUUID: node ?? assignment.nodeUUID,
            controlNodeUUID: control ?? assignment.controlNodeUUID,
            clusterOperationUUID: operation ?? assignment.clusterOperationUUID,
            verification: ImageTrustVerificationRecord(
                projectID: "project-example", serviceName: service, descriptorDigest: digest,
                policySHA256: policySHA256 ?? material.policySHA256, evidenceGraphSHA256: String(repeating: evidenceGraphDigit, count: 64),
                evidenceDiscoveryID: "recorded-discovery", trustedRootSHA256: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
                verifierVersion: "v1", matchedAuthorityIDs: ["release"], threshold: 1, outcome: outcome, exceptionID: exception,
                operationGroupID: UUID().uuidString.lowercased(), createdAt: ISO8601DateFormatter().string(from: worker.time())
            ),
            material: material
        )
    }
}
