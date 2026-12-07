import Foundation
import HostwrightControlPlane
import HostwrightCore
import HostwrightManifest
import HostwrightReconciler
@testable import HostwrightRuntime
@testable import HostwrightState
import Synchronization
import XCTest
#if HOSTWRIGHT_TEST_RUNTIME
@testable import HostwrightDaemon
#endif

final class DaemonClusterReplicaInventoryTests: XCTestCase {
    func testWorkerReadsExactPersistedReplicaAndWithholdsLogsIfNativeIdentityChanges() async throws {
        try await verifyReplica(recording: false)
    }

    #if HOSTWRIGHT_TEST_RUNTIME
    func testRehearsalReadsRecordedReplicaAndActionsOnlyInRecordingMode() async throws {
        try await verifyReplica(recording: true)
    }
    #endif

    private func verifyReplica(recording: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-inventory-replica-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        try store.migrate()
        let authority = try workerAuthority(store)
        let project = UUID()
        let operation = UUID()
        let resource = UUID()
        let fence = UUID()
        let manifest = try ManifestCanonicalEncoder.encode(ManifestValidator.validated("""
            version: 3
            project: replica
            services:
              web:
                image: local/web:latest
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
            """))
        let placement = ClusterReplicaPlacement(serviceName: "web", replicaIndex: 0, nodeUUID: authority.nodeUUID, epoch: 1)
        let placementID = try XCTUnwrap(UUID(uuidString: placement.placementID(projectUUID: project)))
        let map = ClusterPlacementMap(projectUUID: project, replicas: [placement])
        let inputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: manifest,
            canonicalPlacementMapJSON: String(decoding: try ControlPlaneCanonicalJSON.encode(map), as: UTF8.self))
        let identity = RuntimeServiceIdentity(projectName: "replica", serviceName: "web")
        let identifier = RuntimeManagedResourceIdentity.resourceIdentifier(for: identity)
        let node = try LifecyclePlanNode(
            key: "create-web", action: .create, serviceName: "web", resourceIdentifier: identifier,
            resourceUUID: resource.uuidString.lowercased(), resourceGeneration: 1, fencingToken: fence.uuidString.lowercased(),
            clusterPlacement: .init(nodeUUID: authority.nodeUUID, placementID: placementID, epoch: 1)
        )
        let offer = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: project, generation: 1, fencingToken: fence, inputs: inputs)
        let plan = try LifecyclePlan(
            command: .up, projectID: "project-replica", projectName: "replica", projectResourceUUID: project.uuidString.lowercased(),
            projectGeneration: 1, providerID: .appleContainerCLI, providerGeneration: 1, manifestSHA256: inputs.manifestSHA256,
            observationSHA256: String(repeating: "a", count: 64), capabilitySHA256: String(repeating: "b", count: 64), nodes: [node],
            clusterScope: .init(nodeUUID: authority.nodeUUID, assignmentGeneration: 1, placementMapSHA256: inputs.placementMapSHA256,
                                fencingToken: fence, operationUUID: operation, remoteGates: [])
        )
        let binding = try offer.confirmed(nodePlanSHA256: plan.planSHA256)
        let intent = try LifecycleSagaExecutor.acceptedWorkerIntent(plan)
        XCTAssertEqual(try ClusterWorkerAssignmentJournal(store: store).accept(
            binding, inputs: inputs, operationUUID: operation, authority: authority, intent: intent
        ), .accepted)
        let timestamp = ISO8601DateFormatter().string(from: Date())
        _ = try store.operationGroups.resumeInterrupted(
            groupID: intent.id, expectedFencingToken: intent.fencingToken, lockOwner: "replica-reader-fixture",
            lockExpiresAt: ISO8601DateFormatter().string(from: Date().addingTimeInterval(60)), updatedAt: timestamp
        )
        try store.operationGroups.finish(groupID: intent.id, status: .succeeded, checkpoint: "verified",
                                         manualRecoveryHintRedacted: "", updatedAt: timestamp, metadataJSONRedacted: "{}")
        try store.desiredStates.registerProjectForAdmission(.init(
            id: plan.projectID, name: plan.projectName, manifestPath: nil, manifestHash: inputs.manifestSHA256,
            createdAt: timestamp, updatedAt: timestamp, resourceUUID: project.uuidString.lowercased(),
            manifestVersion: HostwrightContractVersions.manifest, mutationProvider: plan.providerID.rawValue, providerGeneration: 1
        ))
        try store.ownership.upsert(.init(
            id: resource.uuidString.lowercased(), resourceIdentifier: identifier, resourceType: "container",
            projectID: plan.projectID, serviceName: "web", runtimeAdapter: RuntimeProviderID.appleContainerCLI.rawValue,
            createdAt: timestamp, observedAt: timestamp, cleanupEligible: true, metadataJSONRedacted: "{}",
            identityVersion: RuntimeManagedResourceIdentity.currentVersion,
            resourceUUID: resource.uuidString.lowercased(), projectResourceUUID: project.uuidString.lowercased(),
            fencingToken: fence.uuidString.lowercased(), clusterPlacement: node.clusterPlacement
        ))

        let evidence = RuntimeInventoryOwnershipEvidence(
            resourceUUID: resource.uuidString.lowercased(), projectUUID: project.uuidString.lowercased(),
            resourceGeneration: 1, projectGeneration: 1, providerID: .appleContainerCLI, providerGeneration: 1,
            fencingToken: fence.uuidString.lowercased()
        )
        let target = try ClusterDependencyTarget(projectUUID: project, nodeUUID: authority.nodeUUID,
            placementID: placementID, placementEpoch: 1, assignmentGeneration: binding.generation)

        #if HOSTWRIGHT_TEST_RUNTIME
        if recording {
            let runtime = HostwrightTestRecordingRuntime(homeDirectory: root, useLifecycleBinding: true)
            let capability = try await runtime.capabilitySnapshot()
            let context = RuntimeMutationContext(
                providerID: .appleContainerCLI, capabilitySHA256: capability.canonicalSHA256,
                operationID: operation.uuidString.lowercased(), resourceUUID: evidence.resourceUUID, resourceGeneration: 1,
                projectResourceUUID: evidence.projectUUID, projectGeneration: 1, providerGeneration: 1,
                fencingToken: evidence.fencingToken
            )
            let confirmation = RuntimeMutationConfirmation(confirmed: true, reason: "rehearsal", context: context)
            let desired = DesiredRuntimeService(
                identity: identity, image: "local/web@sha256:" + String(repeating: "a", count: 64)
            )
            for action in [PlannedRuntimeActionKind.create, .start] {
                _ = try await runtime.execute(.init(
                    kind: action, identity: identity, resourceIdentifier: identifier, isDestructive: false,
                    summary: action.rawValue, desiredService: desired
                ), confirmation: confirmation)
            }
            let productionReader = ClusterAssignedReadinessCollection(store: store, runtime: { _ in runtime })
            do {
                _ = try await productionReader.observeReplicas([target], binding: binding, operationUUID: operation, authority: authority)
                XCTFail("Production inspection must reject recording inventory.")
            } catch RuntimeInventoryError.invalidAuthority {}

            let reader = ClusterAssignedReadinessCollection(store: store, runtime: { _ in runtime }, allowRecordingInventory: true)
            let samples = try await reader.observeReplicas([target], binding: binding, operationUUID: operation, authority: authority)
            XCTAssertEqual(samples.first?.observation?.lifecycle, .running)
            XCTAssertNotNil(samples.first?.observation?.runtimeInstanceUUID)
            let tail = try await reader.replicaLogs(target, binding: binding, operationUUID: operation, lineLimit: 1, authority: authority)
            XCTAssertEqual(tail, .tail(try ClusterReplicaLogTail(lineLimit: 1, raw: "Recorded start web")))

            let reopened = HostwrightTestRecordingRuntime(homeDirectory: root, useLifecycleBinding: true)
            let persisted = try await reopened.inventory()
            XCTAssertEqual(persisted.authority, .testRecordingRuntimeLedger)
            XCTAssertEqual(persisted.containers.first?.runtimeID, samples.first?.observation?.runtimeInstanceUUID?.uuidString.lowercased())
            return
        }
        #endif

        let originalInstance = UUID()
        let recorded = try inventory(identifier: identifier, runtimeID: originalInstance.uuidString.lowercased(), identity: identity, evidence: evidence)
        let replacement = try inventory(identifier: identifier, runtimeID: UUID().uuidString.lowercased(), identity: identity, evidence: evidence)
        let adapter = ReplicaReadAdapter(snapshot: recorded, replacement: replacement) {
            try store.withValidatedConnection { connection in
                try connection.run("UPDATE ownership_records SET fencing_token = ? WHERE resource_uuid = ?",
                    bindings: [.text(UUID().uuidString.lowercased()), .text(resource.uuidString.lowercased())])
            }
        }
        let reader = ClusterAssignedReadinessCollection(store: store, runtime: { _ in adapter })
        let samples = try await reader.observeReplicas([target], binding: binding, operationUUID: operation, authority: authority)
        let observed = try XCTUnwrap(samples.first?.observation)
        XCTAssertEqual(observed.lifecycle, .running)
        XCTAssertEqual(observed.resourceUUID, resource)
        XCTAssertEqual(observed.runtimeInstanceUUID, originalInstance)
        func log() async throws -> ClusterReplicaLogRead {
            try await reader.replicaLogs(target, binding: binding, operationUUID: operation, lineLimit: 1, authority: authority)
        }
        let tail = try await log()
        XCTAssertEqual(tail, .tail(try ClusterReplicaLogTail(lineLimit: 1, raw: "token=fixture-native-secret\n")))

        adapter.changeDuringLog.withLock { $0 = .replaceInstance }
        do {
            _ = try await log()
            XCTFail("A replacement native instance must withhold the in-flight log tail.")
        } catch let error as ClusterAssignmentStateError {
            XCTAssertEqual(error, .staleAssignment)
        }

        adapter.inventoryChanged.withLock { $0 = false }
        adapter.changeDuringLog.withLock { $0 = .changeOwnership }
        do {
            _ = try await log()
            XCTFail("A changed ownership record must withhold the in-flight log tail.")
        } catch let error as ClusterAssignmentStateError {
            XCTAssertEqual(error, .staleAssignment)
        }
    }

    private func workerAuthority(_ store: SQLiteStateStore) throws -> ClusterWorkerAssignmentAuthority {
        let cluster = UUID()
        let worker = UUID()
        let control = UUID()
        let pin = String(repeating: "c", count: 64)
        try store.withValidatedConnection {
            try $0.run("""
                INSERT INTO cluster_membership (singleton, cluster_uuid, node_uuid, control_node_uuid, ca_certificate_sha256,
                    certificate_generation, membership_epoch) VALUES (1, ?, ?, ?, ?, 1, 1)
                """, bindings: [cluster, worker, control].map { .text($0.uuidString.lowercased()) } + [.text(pin)])
        }
        return try ClusterWorkerAssignmentAuthority(
            clusterUUID: cluster, nodeUUID: worker, controlNodeUUID: control, caSHA256: pin, certificateGeneration: 1,
            membershipEpoch: 1, controlRelease: HostwrightIdentity.version, expiresAt: Date().addingTimeInterval(60)
        )
    }

    private func inventory(
        identifier: String, runtimeID: String, identity: RuntimeServiceIdentity, evidence: RuntimeInventoryOwnershipEvidence
    ) throws -> RuntimeInventory {
        let container = RuntimeInventoryContainer(
            runtimeID: runtimeID, name: identifier, imageReference: "local/web:latest", lifecycle: .running,
            health: .init(availability: .notConfigured),
            labels: RuntimeManagedResourceIdentity.labels(for: identity).map { .init(key: $0.key, value: $0.value) },
            ownership: evidence, initConfiguration: .init(executable: "/bin/sh", arguments: [], environment: []),
            ports: [], mounts: [], networks: [], services: []
        )
        let normalized = try RuntimeInventoryBuilder.build(
            machine: .init(state: .running, operatingSystem: "macOS", architecture: "arm64", runtimeVersion: "test", services: []),
            containers: [container], images: [], networks: [], volumes: []
        )
        return try RuntimeInventoryBuilder.markRuntimeListAuthoritative(normalized, source: .appleContainerCLIRuntimeList)
    }
}

private final class ReplicaReadAdapter: RuntimeAdapter {
    enum LogChange { case none, replaceInstance, changeOwnership }

    let changeDuringLog = Mutex(LogChange.none)
    let inventoryChanged = Mutex(false)
    private let changeOwnership: @Sendable () throws -> Void
    let snapshot: RuntimeInventory
    let replacement: RuntimeInventory

    init(snapshot: RuntimeInventory, replacement: RuntimeInventory, changeOwnership: @escaping @Sendable () throws -> Void) {
        self.snapshot = snapshot
        self.replacement = replacement
        self.changeOwnership = changeOwnership
    }

    func metadata() async -> RuntimeAdapterMetadata {
        .init(providerID: .appleContainerCLI, adapterName: "replica-reader-fixture", adapterVersion: "test",
              runtimeName: "test", runtimeVersion: nil, supportsMutation: false, capabilities: [.readOnlyObservation])
    }

    func capabilities() async throws -> [RuntimeCapability] { [.readOnlyObservation] }

    func capabilitySnapshot() async throws -> RuntimeCapabilitySnapshot {
        .init(
            descriptor: .init(providerID: .appleContainerCLI, components: [],
                              minimumMacOSVersion: RuntimeProviderCapabilityContract.minimumMacOSVersion, supportedArchitectures: [.arm64]),
            host: .init(macOSVersion: .init(major: 26, minor: 0, patch: 0), macOSBuild: "fixture", architecture: .arm64),
            features: []
        )
    }

    func inventory() async throws -> RuntimeInventory {
        inventoryChanged.withLock { $0 } ? replacement : snapshot
    }

    func logs(for service: ObservedRuntimeService, tail: Int) async throws -> RuntimeLogResult {
        XCTAssertEqual(service.resourceIdentifier, snapshot.containers.first?.name)
        XCTAssertEqual(service.ownership, snapshot.containers.first?.ownership)
        switch changeDuringLog.withLock({ $0 }) {
        case .none: break
        case .replaceInstance: inventoryChanged.withLock { $0 = true }
        case .changeOwnership: try changeOwnership()
        }
        return .init(identity: service.identity, text: "token=fixture-native-secret\n", lineLimit: tail)
    }

    func observe(desiredState: DesiredRuntimeState) async throws -> ObservedRuntimeState {
        throw RuntimeAdapterError.capabilityUnavailable(.readOnlyObservation)
    }

    func plan(desiredState: DesiredRuntimeState, observedState: ObservedRuntimeState) async throws -> RuntimePlan {
        throw RuntimeAdapterError.capabilityUnavailable(.readOnlyObservation)
    }

    func execute(_ action: PlannedRuntimeAction, confirmation: RuntimeMutationConfirmation?) async throws -> RuntimeEvent {
        throw RuntimeAdapterError.mutationUnavailableByPolicy("The replica fixture does not mutate runtime state.")
    }
}
