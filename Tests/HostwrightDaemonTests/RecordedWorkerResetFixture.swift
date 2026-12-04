#if HOSTWRIGHT_TEST_RUNTIME
import CryptoKit
import Foundation
import HostwrightControlPlane
import HostwrightRuntime
import Security
import XCTest
@testable import HostwrightCLI
@testable import HostwrightCluster
@testable import HostwrightDaemon
@testable import HostwrightState

enum RecordedWorkerResetFixture {
    static func startService(
        _ service: String, project: UUID, runtime: HostwrightTestRecordingRuntime
    ) async throws -> RuntimeMutationContext {
        let capabilities = try await runtime.capabilitySnapshot()
        let identity = RuntimeServiceIdentity(projectName: "rehearsal", serviceName: service)
        let desired = DesiredRuntimeService(
            identity: identity, image: "registry.invalid/\(service)@sha256:" + String(repeating: "a", count: 64)
        )
        let context = RuntimeMutationContext(
            providerID: .appleContainerCLI, capabilitySHA256: capabilities.canonicalSHA256,
            operationID: UUID().uuidString.lowercased(), resourceUUID: UUID().uuidString.lowercased(),
            resourceGeneration: 1, projectResourceUUID: project.uuidString.lowercased(),
            projectGeneration: 1, providerGeneration: 1, fencingToken: UUID().uuidString.lowercased()
        )
        let confirmation = RuntimeMutationConfirmation(confirmed: true, reason: "Recording fixture", context: context)
        for kind in [PlannedRuntimeActionKind.create, .start] {
            _ = try await runtime.execute(PlannedRuntimeAction(
                kind: kind, identity: identity, resourceIdentifier: identity.managedResourceIdentifier,
                isDestructive: false, summary: "Prepare recorded service", desiredService: desired
            ), confirmation: confirmation)
        }
        return context
    }

    static func seedAcceptedPlacement(
        store: SQLiteStateStore, project: UUID, worker: UUID, cluster: UUID, control: UUID,
        authority: String, epoch: Int64, context: RuntimeMutationContext
    ) throws {
        let projectKey = project.uuidString.lowercased()
        let node = worker.uuidString.lowercased()
        let assignment = UUID().uuidString.lowercased()
        let digest = String(repeating: "a", count: 64)
        let placementMap = """
        {"projectUUID":"\(projectKey)","replicas":[{"serviceName":"api","replicaIndex":0,"nodeUUID":"\(node)","epoch":\(epoch)}]}
        """
        try store.withValidatedConnection { connection in
            try connection.transaction {
                try connection.run("""
                    INSERT INTO projects (id, name, manifest_hash, created_at, updated_at)
                    VALUES ('project-rehearsal', 'rehearsal', ?, '2026-08-02T00:00:00Z', '2026-08-02T00:00:00Z')
                    """, bindings: [.text(digest)])
                try connection.run("""
                    INSERT INTO cluster_accepted_assignments (
                        assignment_uuid, project_uuid, cluster_uuid, generation, fencing_token,
                        manifest_sha256, placement_map_sha256, node_plan_sha256
                    ) VALUES (?, ?, ?, 1, ?, ?, ?, ?)
                    """, bindings: [
                        .text(assignment), .text(projectKey), .text(cluster.uuidString.lowercased()), .text(context.fencingToken),
                        .text(digest), .text(digest), .text(digest),
                    ])
                try connection.run("""
                    INSERT INTO cluster_assignment_recovery_inputs (
                        assignment_uuid, cluster_uuid, node_uuid, control_node_uuid, authority_sha256, accepted_release,
                        cluster_operation_uuid, canonical_manifest, placement_map_json
                    ) VALUES (?, ?, ?, ?, ?, '0.0.3-dev.1', ?, 'version: 3', ?)
                    """, bindings: [
                        .text(assignment), .text(cluster.uuidString.lowercased()), .text(node), .text(control.uuidString.lowercased()), .text(authority),
                        .text(context.operationID), .text(placementMap),
                    ])
            }
        }
        let identity = RuntimeServiceIdentity(projectName: "rehearsal", serviceName: "api")
        let placement = try XCTUnwrap(UUID(uuidString: ClusterOwnershipPlacement.identifier(
            projectUUID: project, service: "api", replicaIndex: 0, nodeUUID: worker, epoch: epoch
        )))
        let timestamp = "2026-08-02T00:00:00Z"
        try store.ownership.upsert(OwnershipRecord(
            id: "scoped-api", resourceIdentifier: identity.managedResourceIdentifier, resourceType: "container",
            projectID: "project-rehearsal", serviceName: "api", runtimeAdapter: context.providerID.rawValue,
            createdAt: timestamp, observedAt: timestamp, cleanupEligible: true, metadataJSONRedacted: "{}",
            identityVersion: RuntimeManagedResourceIdentity.currentVersion, resourceUUID: context.resourceUUID,
            projectResourceUUID: projectKey, fencingToken: context.fencingToken,
            clusterPlacement: try ClusterOwnershipPlacement(nodeUUID: worker, placementID: placement, epoch: epoch)
        ))
    }
}

struct LoadedRemovalWorkload {
    private let runtime: HostwrightTestRecordingRuntime
    private let owned: RuntimeMutationContext
    private let unrelated: RuntimeMutationContext
    private let target: String
    private let planSHA256: String
    private let beforeActions: [HostwrightTestRecordingRuntime.Action]
    private let credentialReferences: [ClusterCertificateOwnedReferences]

    init(
        runtime: HostwrightTestRecordingRuntime, store: SQLiteStateStore,
        credential: ClusterWorkerMembershipRepository.Credential, keychain: SecKeychain
    ) throws {
        let project = UUID()
        let (owned, unrelated) = try hostwrightWaitForAsync {
            let owned = try await RecordedWorkerResetFixture.startService("api", project: project, runtime: runtime)
            let unrelated = try await RecordedWorkerResetFixture.startService("web", project: project, runtime: runtime)
            return (owned, unrelated)
        }
        try RecordedWorkerResetFixture.seedAcceptedPlacement(
            store: store, project: project, worker: credential.nodeUUID, cluster: credential.clusterUUID,
            control: credential.controlNodeUUID, authority: credential.authoritySHA256,
            epoch: credential.membershipEpoch, context: owned
        )
        let plan = try ClusterWorkerResetRepository(store: store).preview()
        XCTAssertEqual(plan.targets.map(\.ownership.resourceUUID), [owned.resourceUUID])
        let installation = ClusterWorkerEnrollmentInstallation(store: store, keychain: keychain)
        let references = try [ClusterCertificateRole.nodeAgentServer, .nodeAgentClient].map {
            try installation.activeIdentity(role: $0).credential.references
        }
        let before = try hostwrightWaitForAsync {
            let inventory = try await runtime.inventory()
            let actions = try await runtime.recordedActions()
            return (inventory, actions)
        }
        XCTAssertEqual(before.0.authority, .testRecordingRuntimeLedger)
        XCTAssertEqual(before.1.map(\.kind), ["create", "start", "create", "start"])
        self.runtime = runtime
        self.owned = owned
        self.unrelated = unrelated
        target = try XCTUnwrap(plan.targets.first).resourceIdentifier
        planSHA256 = try plan.sha256()
        beforeActions = before.1
        credentialReferences = references
        verifyInventory(before.0, ownedLifecycle: .running)
        verifyCredentialItems(in: keychain, expected: errSecSuccess)
    }

    func verifyCompletion(
        _ reset: ClusterWorkerResetRepository.Reset, removal: ClusterWorkerRemovalIntent,
        store: SQLiteStateStore, keychain: SecKeychain
    ) throws {
        XCTAssertEqual(reset.planSHA256, planSHA256)
        let removalBytes = try ControlPlaneCanonicalJSON.encode(removal)
        let removalDigest = SHA256.hash(data: removalBytes).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(reset.removalProofSHA256, removalDigest)
        verifyCredentialItems(in: keychain, expected: errSecItemNotFound)
        let after = try hostwrightWaitForAsync { [runtime] in
            let inventory = try await runtime.inventory()
            let actions = try await runtime.recordedActions()
            return (inventory, actions)
        }
        XCTAssertEqual(after.1, beforeActions + [.init(kind: "stop", service: "api", resource: target)])
        verifyInventory(after.0, ownedLifecycle: .stopped)
        XCTAssertEqual(try store.events.loadAll().filter { $0.type == "cluster.node.reset" }.count, 1)
    }

    private func verifyInventory(_ inventory: RuntimeInventory, ownedLifecycle: RuntimeInventoryLifecycleState) {
        XCTAssertEqual(inventory.containers.first { $0.ownership?.resourceUUID == owned.resourceUUID }?.lifecycle, ownedLifecycle)
        XCTAssertEqual(inventory.containers.first { $0.ownership?.resourceUUID == unrelated.resourceUUID }?.lifecycle, .running)
    }

    private func verifyCredentialItems(in keychain: SecKeychain, expected: OSStatus) {
        for references in credentialReferences {
            for (itemClass, reference) in [(kSecClassKey, references.keyPersistentReference),
                                           (kSecClassCertificate, references.certificatePersistentReference)] {
                let query: [CFString: Any] = [
                    kSecClass: itemClass,
                    kSecMatchItemList: [reference],
                    kSecMatchSearchList: [keychain],
                    kSecUseAuthenticationUI: kSecUseAuthenticationUIFail,
                    kSecMatchLimit: kSecMatchLimitOne,
                    kSecReturnRef: true
                ]
                var item: CFTypeRef?
                XCTAssertEqual(SecItemCopyMatching(query as CFDictionary, &item), expected)
            }
        }
    }
}
#endif
