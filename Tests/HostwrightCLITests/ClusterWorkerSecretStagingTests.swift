import Foundation
import HostwrightCluster
import HostwrightCore
import HostwrightManifest
import HostwrightReconciler
import HostwrightRegistry
import HostwrightSecrets
import Security
import Synchronization
@testable import HostwrightState
import XCTest
@testable import HostwrightCLI

final class ClusterWorkerSecretStagingTests: XCTestCase {
    func testConfirmedWorkerSecretDeliveryActivatesAndRevokesExactGeneration() throws {
        try exerciseWorkerSecretDelivery(withImageTrust: false)
    }

    func testConfirmedWorkerSecretDeliveryPreservesDelegatedImageTrust() throws {
        try exerciseWorkerSecretDelivery(withImageTrust: true)
    }

    func testConfirmedWorkerSecretDeliveryInIsolatedKeychain() throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["HOSTWRIGHT_RUN_ISOLATED_WORKER_KEYCHAIN"] == "1",
                          "Run only in an isolated worker session with a disposable file Keychain.")
        let path = try XCTUnwrap(environment["HOSTWRIGHT_WORKER_TEST_KEYCHAIN"])
        let file = URL(fileURLWithPath: path)
        guard path.hasPrefix("/"),
              file.lastPathComponent == "hostwright-worker-test.keychain-db",
              file.resolvingSymlinksInPath().lastPathComponent == file.lastPathComponent else {
            return XCTFail("Supply the absolute path to the disposable worker Keychain.")
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              attributes[.referenceCount] as? Int == 1 else {
            return XCTFail("The disposable worker Keychain must be a regular file with one link.")
        }
        var keychain: SecKeychain?
        XCTAssertEqual(path.withCString { SecKeychainOpen($0, &keychain) }, errSecSuccess)
        let keychainStore = MacOSKeychainSecretStore(keychain: try XCTUnwrap(keychain))
        let unrelated = try HostwrightSecretReference(service: "hostwright.worker-test", account: UUID().uuidString)
        let unrelatedID = UUID()
        let unrelatedValue = try HostwrightSecretValue(UUID().uuidString)
        _ = try keychainStore.create(reference: unrelated, value: unrelatedValue, itemID: unrelatedID)
        defer { XCTAssertNoThrow(try keychainStore.delete(reference: unrelated, expectedItemID: unrelatedID)) }

        try exerciseWorkerSecretDelivery(withImageTrust: false, keychain: keychainStore)
        let preserved = try keychainStore.readManagedValue(reference: unrelated, expectedItemID: unrelatedID)
        XCTAssertTrue(preserved.dataString() == unrelatedValue.dataString())
    }

    private func exerciseWorkerSecretDelivery(withImageTrust: Bool, keychain: MacOSKeychainSecretStore? = nil) throws {
        try withFixture { fixture in
            try fixture.wait { await fixture.adapter.useAuthoritativeInventory() }
            let cluster = UUID()
            let worker = UUID()
            let control = UUID()
            let project = UUID()
            let operation = UUID()
            let ca = String(repeating: "a", count: 64)
            try fixture.store.withValidatedConnection {
                try $0.run("""
                    INSERT INTO cluster_membership (singleton, cluster_uuid, node_uuid, control_node_uuid,
                        ca_certificate_sha256, certificate_generation, membership_epoch) VALUES (1, ?, ?, ?, ?, 1, 1)
                    """, bindings: [
                        .text(cluster.uuidString.lowercased()), .text(worker.uuidString.lowercased()),
                        .text(control.uuidString.lowercased()), .text(ca),
                    ])
            }
            let authority = try ClusterWorkerAssignmentAuthority(
                clusterUUID: cluster, nodeUUID: worker, controlNodeUUID: control, caSHA256: ca,
                certificateGeneration: 1, membershipEpoch: 1, controlRelease: HostwrightIdentity.version,
                expiresAt: Date().addingTimeInterval(300)
            )
            let digest = String(repeating: "a", count: 64)
            let trustManifest = withImageTrust ? """
                imagePolicy: require-digest
                imageTrust:
                  threshold: 1
                  authorities:
                    - id: release
                      type: keyed
                      publicKey: /var/empty/hostwright-secret-trust-fixture.pub

                """ : ""
            let manifest = try ManifestValidator.validated("""
                version: 3
                project: demo
                \(trustManifest)\
                services:
                  web:
                    image: registry.example/api@sha256:\(digest)
                    resources:
                      requests: {cpus: 1, memory: 256MiB}
                      limits: {cpus: 1, memory: 256MiB}
                    secretEnv:
                      TOKEN: keychain://fixture-test/private-reference
                """)
            let placement = ClusterReplicaPlacement(serviceName: "web", replicaIndex: 0, nodeUUID: worker, epoch: 3)
            let map = ClusterPlacementMap(projectUUID: project, replicas: [placement])
            let inputs = try ClusterAssignmentRecoveryInputs(
                canonicalManifest: ManifestCanonicalEncoder.encode(manifest),
                canonicalPlacementMapJSON: String(decoding: JSONEncoder().encode(map), as: UTF8.self)
            )
            let offer = try ClusterAssignmentOffer(
                assignmentUUID: UUID(), projectUUID: project, generation: 1, fencingToken: UUID(), inputs: inputs
            )
            let material = try manifest.imageTrust.map {
                try ImageTrustPolicyMaterial.binding(
                    policy: ManifestImageTrustPolicy.make(from: $0), trustedRootSHA256: nil,
                    authorityMaterialSHA256: ["release": String(repeating: "b", count: 64)]
                )
            }
            func evidence(for offer: ClusterAssignmentOffer, operation: UUID) -> ClusterDelegatedImageTrustBundle? {
                guard let material else { return nil }
                let verification = ImageTrustVerificationRecord(
                    projectID: "project-demo", serviceName: "web", descriptorDigest: "sha256:\(digest)",
                    policySHA256: material.policySHA256, evidenceGraphSHA256: String(repeating: "b", count: 64),
                    evidenceDiscoveryID: "secret-trust-fixture", trustedRootSHA256: lifecycleSHA256(Data()),
                    verifierVersion: "v1", matchedAuthorityIDs: ["release"], threshold: 1, outcome: "passed",
                    operationGroupID: UUID().uuidString.lowercased(), createdAt: ISO8601DateFormatter().string(from: Date())
                )
                return .init(policySHA256: material.policySHA256, records: [
                    .init(offer: offer, nodeUUID: worker, controlNodeUUID: control, clusterOperationUUID: operation,
                          verification: verification, material: material)
                ])
            }
            let imageTrust = evidence(for: offer, operation: operation)
            var configured = try fixture.localSchedulerEnvironment(nodeID: worker)
            configured.clusterSecretDeliveryEnabled = true
            let secretSentinel = OfflineRecoverySecretSentinel()
            configured.secretResolver = { secretSentinel }
            let engine = ClusterWorkerLifecyclePlanning(environment: configured)
            let journal = ClusterWorkerAssignmentJournal(store: fixture.store)
            let generations: [UUID: Int64] = [worker: 1]
            let plan = try engine.preview(
                options: fixture.options(command: .up, dryRun: true), offer: offer,
                operationUUID: operation, assignmentGenerations: generations, authority: authority, imageTrust: imageTrust
            )
            XCTAssertEqual(plan.clusterScope?.imageTrustPolicySHA256, material?.policySHA256)
            XCTAssertNil(try journal.current(project: project))
            let invalid = fixture.options(command: .up, dryRun: false, confirmation: String(repeating: "b", count: 64))
            XCTAssertThrowsError(try engine.stageSecrets(
                options: invalid, offer: offer, operationUUID: operation, assignmentGenerations: generations,
                authority: authority, imageTrust: imageTrust, requireLiveSession: {}
            ))
            XCTAssertNil(try journal.current(project: project))
            enum LinkFailure: Error { case retired }
            let confirm = fixture.options(command: .up, dryRun: false, confirmation: plan.planSHA256)
            XCTAssertThrowsError(try engine.stageSecrets(
                options: confirm, offer: offer, operationUUID: operation, assignmentGenerations: generations,
                authority: authority, imageTrust: imageTrust, requireLiveSession: { throw LinkFailure.retired }
            )) { XCTAssertEqual($0 as? LinkFailure, .retired) }
            XCTAssertNil(try journal.current(project: project))
            XCTAssertTrue(try fixture.store.operationGroups.loadAll().isEmpty)

            var disabledEnvironment = configured
            disabledEnvironment.clusterSecretDeliveryEnabled = false
            let disabled = ClusterWorkerLifecyclePlanning(environment: disabledEnvironment)
            XCTAssertThrowsError(try disabled.preview(
                options: fixture.options(command: .up, dryRun: true), offer: offer,
                operationUUID: operation, assignmentGenerations: generations, authority: authority, imageTrust: imageTrust
            )) { XCTAssertEqual(($0 as? HostwrightDiagnostic)?.code, .secretDenied) }
            XCTAssertThrowsError(try disabled.stageSecrets(
                options: confirm, offer: offer, operationUUID: operation, assignmentGenerations: generations,
                authority: authority, imageTrust: imageTrust, requireLiveSession: {}
            )) { XCTAssertEqual(($0 as? HostwrightDiagnostic)?.code, .secretDenied) }
            XCTAssertNil(try journal.current(project: project))
            XCTAssertTrue(try fixture.store.operationGroups.loadAll().isEmpty)

            if withImageTrust {
                XCTAssertThrowsError(try engine.stageSecrets(
                    options: confirm, offer: offer, operationUUID: operation, assignmentGenerations: generations,
                    authority: authority, requireLiveSession: {}
                )) { XCTAssertTrue($0 is ClusterDelegatedImageTrustError) }
                XCTAssertNil(try journal.current(project: project))
            }
            let receipt = try engine.stageSecrets(options: confirm, offer: offer, operationUUID: operation,
                                                  assignmentGenerations: generations, authority: authority, imageTrust: imageTrust, requireLiveSession: {})
            let reopened = SQLiteStateStore(configuration: fixture.store.configuration)
            let retained = try XCTUnwrap(ClusterWorkerAssignmentJournal(store: reopened).current(project: project))
            XCTAssertEqual(retained.binding.nodePlanSHA256, plan.planSHA256)
            let saved = try XCTUnwrap(reopened.operationGroups.latest(groupIdempotencyKey: plan.planSHA256))
            XCTAssertEqual(saved.status, .interrupted)
            XCTAssertEqual(saved.checkpoint, "intent-persisted")
            XCTAssertEqual(receipt.operationUUID, operation)
            XCTAssertEqual(receipt.assignmentUUID, offer.assignmentUUID)
            XCTAssertEqual(receipt.bindings.count, 1)
            let scope = try XCTUnwrap(receipt.bindings.first)
            XCTAssertEqual(scope.name, "TOKEN")
            XCTAssertEqual(scope.workloadUUID.uuidString.lowercased(), placement.placementID(projectUUID: project))
            XCTAssertEqual(scope.serviceName, "web")
            XCTAssertEqual(scope.nodeUUID, worker)
            XCTAssertFalse(String(describing: receipt).contains("private-reference"))

            XCTAssertEqual(try engine.stageSecrets(options: confirm, offer: offer, operationUUID: operation,
                                                   assignmentGenerations: generations, authority: authority, imageTrust: imageTrust, requireLiveSession: {}), receipt)
            XCTAssertThrowsError(try engine.stageSecrets(options: confirm, offer: offer, operationUUID: UUID(),
                                                        assignmentGenerations: generations, authority: authority, imageTrust: imageTrust, requireLiveSession: {}))
            XCTAssertThrowsError(try fixture.wait {
                try await engine.executeOffer(options: confirm, offer: offer, operationUUID: operation,
                    assignmentGenerations: generations, authority: authority, imageTrust: imageTrust)
            }) {
                XCTAssertEqual(($0 as? HostwrightDiagnostic)?.code, .secretDenied)
            }
            XCTAssertEqual(try fixture.store.operationGroups.loadAll().count, 1)
            XCTAssertTrue(try fixture.adapterSnapshot().mutations.isEmpty)
            XCTAssertEqual(secretSentinel.count, 0)
            let managedReference = try ClusterWorkerSecretItem.reference(scope.bindingUUID)
            defer { try? keychain?.delete(reference: managedReference, expectedItemID: scope.bindingUUID) }
            let installed = Mutex((value: Optional<HostwrightSecretValue>.none, writes: 0, live: true))
            let storage = ClusterWorkerSecretInstallation.Storage(
                read: { reference, itemID in
                    XCTAssertEqual(itemID, scope.bindingUUID)
                    if let keychain { return try keychain.readManagedValue(reference: reference, expectedItemID: itemID) }
                    return try installed.withLock {
                        guard let value = $0.value else { throw SecretStoreError.notFound("fixture item") }
                        return value
                    }
                },
                create: { reference, value, itemID in
                    XCTAssertEqual(itemID, scope.bindingUUID)
                    _ = try keychain?.create(reference: reference, value: value, itemID: itemID)
                    installed.withLock {
                        $0.value = value
                        $0.writes += 1
                        $0.live = false
                    }
                },
                delete: { reference, itemID in
                    XCTAssertEqual(itemID, scope.bindingUUID)
                    try keychain?.delete(reference: reference, expectedItemID: itemID)
                    installed.withLock { $0.value = nil }
                }
            )
            let installer = ClusterWorkerSecretInstallation(store: fixture.store, storage: storage)
            let payload = try HostwrightSecretValue("fixture-\u{e9}-value")
            let wrongOperation = ClusterWorkerSecretInstallRequest(operationUUID: UUID(), binding: retained.binding, scope: scope)
            XCTAssertThrowsError(try fixture.wait {
                _ = try await installer.authorize(wrongOperation, authority: authority, requireLiveSession: {})
            })
            XCTAssertEqual(installed.withLock { $0.writes }, 0)

            let install = ClusterWorkerSecretInstallRequest(operationUUID: operation, binding: retained.binding, scope: scope)
            XCTAssertThrowsError(try fixture.wait {
                try await installer.install(payload, request: install, authority: authority, requireLiveSession: {
                    guard installed.withLock({ $0.live }) else { throw LinkFailure.retired }
                })
            })
            let bindings = ClusterSecretBindingRepository(store: fixture.store)
            XCTAssertEqual(try bindings.phase(scope, for: retained), .reserved)
            installed.withLock { $0.live = true }
            try fixture.wait {
                let activate = try await installer.authorize(install, authority: authority, requireLiveSession: {})
                try await activate(payload)
            }
            XCTAssertEqual(try bindings.phase(scope, for: retained), .installed)
            XCTAssertEqual(installed.withLock { $0.writes }, 1)

            let equivalentButDifferent = try HostwrightSecretValue("fixture-e\u{301}-value")
            XCTAssertThrowsError(try fixture.wait {
                try await installer.install(equivalentButDifferent, request: install, authority: authority, requireLiveSession: {})
            }) {
                XCTAssertEqual($0 as? ClusterSecretBindingError, .valueConflict)
            }
            XCTAssertEqual(installed.withLock { $0.writes }, 1)
            XCTAssertFalse(try fixture.store.events.loadAll().contains {
                $0.payloadJSONRedacted.contains(payload.dataString()) || $0.message.contains(payload.dataString())
            })
            var workerEnvironment = configured
            workerEnvironment.clusterWorkerSecretStorage = storage
            workerEnvironment.readTextFile = { _ in inputs.canonicalManifest }
            let liveEngine = ClusterWorkerLifecyclePlanning(environment: workerEnvironment)
            let result = try fixture.wait {
                try await liveEngine.executeOffer(options: confirm, offer: offer, operationUUID: operation,
                    assignmentGenerations: generations, authority: authority, imageTrust: imageTrust)
            }
            XCTAssertEqual(result.status, .succeeded)
            let active = try fixture.adapterSnapshot()
            XCTAssertEqual(active.createdSecretValues, [payload.dataString()])
            XCTAssertEqual(active.mutations, [.create, .start])
            XCTAssertFalse(try fixture.stateBytesContain(payload.dataString()))
            XCTAssertEqual(secretSentinel.count, 0)

            let logsArguments = ["logs", "web", fixture.manifestPath, "--state-db", fixture.databasePath]
            let logs = HostwrightCLI.run(arguments: logsArguments, environment: workerEnvironment)
            XCTAssertEqual(logs.exitCode, CLIExitCode.mapped(from: .secretDenied).rawValue, logs.standardError)
            XCTAssertTrue(logs.standardError.contains("Logs are unavailable"))
            XCTAssertFalse(logs.standardOutput.contains(payload.dataString()))

            let scheduleSHA256 = try ClusterReplicaActionGraph(manifest: manifest, placements: map, controlNodeUUID: control)
                .downReplicaSchedule().sha256()
            let downOperation = UUID()
            let down = try ClusterAssignmentOffer(
                assignmentUUID: UUID(), projectUUID: project, generation: 2, fencingToken: UUID(), inputs: inputs
            )
            let downGenerations: [UUID: Int64] = [worker: 2]
            var retiredEnvironment = workerEnvironment
            retiredEnvironment.clusterSecretDeliveryEnabled = false
            let downEngine = ClusterWorkerLifecyclePlanning(environment: retiredEnvironment)
            let downPlan = try downEngine.previewDown(
                options: fixture.options(command: .down, dryRun: true), offer: down, operationUUID: downOperation,
                assignmentGenerations: downGenerations, predecessor: retained.binding, previousOperation: operation,
                scheduleSHA256: scheduleSHA256, authority: authority
            )
            let downOptions = fixture.options(command: .down, dryRun: false, confirmation: downPlan.planSHA256)
            let stopped = try fixture.wait {
                try await downEngine.executeDownOffer(
                    options: downOptions, offer: down, operationUUID: downOperation, assignmentGenerations: downGenerations,
                    previousOperation: operation, scheduleSHA256: scheduleSHA256, wave: .init(predecessor: retained.binding, index: 0),
                    authority: authority, requireLiveSession: {}
                )
            }
            XCTAssertEqual(stopped.status, .succeeded)
            XCTAssertNil(installed.withLock { $0.value })
            if let keychain {
                XCTAssertThrowsError(try keychain.readManagedValue(reference: managedReference, expectedItemID: scope.bindingUUID)) {
                    guard case SecretStoreError.notFound = $0 else { return XCTFail("Expected the retired binding to be absent.") }
                }
            }
            XCTAssertEqual(try fixture.adapterSnapshot().mutations, [.create, .start, .stop])
            XCTAssertFalse(try fixture.stateBytesContain(payload.dataString()))
            let retainedLogs = HostwrightCLI.run(arguments: logsArguments, environment: workerEnvironment)
            XCTAssertEqual(retainedLogs.exitCode, CLIExitCode.mapped(from: .secretDenied).rawValue, retainedLogs.standardError)
            let retainedOffer = try ClusterAssignmentOffer(
                assignmentUUID: UUID(), projectUUID: project, generation: 3, fencingToken: UUID(), inputs: inputs
            )
            let nextOperation = UUID()
            XCTAssertThrowsError(try liveEngine.preview(
                options: fixture.options(command: .up, dryRun: true), offer: retainedOffer,
                operationUUID: nextOperation, assignmentGenerations: [worker: 3], authority: authority,
                imageTrust: evidence(for: retainedOffer, operation: nextOperation)
            )) { XCTAssertEqual(($0 as? HostwrightDiagnostic)?.code, .secretDenied) }
            XCTAssertEqual(try journal.current(project: project)?.binding.assignmentUUID, down.assignmentUUID)
            XCTAssertEqual(try fixture.adapterSnapshot().mutations, [.create, .start, .stop])
        }
    }
}
