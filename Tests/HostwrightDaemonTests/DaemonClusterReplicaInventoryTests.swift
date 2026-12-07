import Foundation
import HostwrightControlPlane
import HostwrightCore
import HostwrightManifest
import HostwrightReconciler
@testable import HostwrightRuntime
@testable import HostwrightState
import Synchronization
import XCTest
@testable import HostwrightDaemon

final class DaemonClusterReplicaInventoryTests: XCTestCase {
    func testWorkerReadsExactPersistedReplicaAndWithholdsLogsIfNativeIdentityChanges() async throws {
        try await exerciseExactReplicaRead(onControl: false)
    }

    func testControlReadsExactPersistedReplicaAndWithholdsLogsIfNativeIdentityChanges() async throws {
        try await exerciseExactReplicaRead(onControl: true)
    }

    func testAppleCLIReadsNamedReplicaAndWithholdsLogsIfContainerTimestampsChange() async throws {
        try await exerciseExactReplicaRead(onControl: true, usesConfiguredName: true)
    }

    private func exerciseExactReplicaRead(onControl: Bool, usesConfiguredName: Bool = false) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-inventory-replica-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        try store.migrate()
        let worker = try onControl ? nil : workerAuthority(store)
        let control: ClusterWorkerRemovalAuthority?
        if onControl {
            _ = try ClusterControlIdentityRepository(store: store).initialize(
                productVersion: HostwrightIdentity.version, hasPersistedCredentials: { false }, recover: { _, _ in nil }
            ) { cluster, node in
                try ClusterControlCertificate(clusterUUID: cluster, nodeUUID: node, generation: 1, authorityDER: Data([1]))
            }
            control = try XCTUnwrap(ClusterWorkerRemovalRepository(store: store).controlAuthority())
        } else {
            control = nil
        }
        let nodeID = try XCTUnwrap(worker?.nodeUUID ?? control?.controlNodeUUID)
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
        let placement = ClusterReplicaPlacement(serviceName: "web", replicaIndex: 0, nodeUUID: nodeID, epoch: 1)
        let placementID = try XCTUnwrap(UUID(uuidString: placement.placementID(projectUUID: project)))
        let map = ClusterPlacementMap(projectUUID: project, replicas: [placement])
        let inputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: manifest,
            canonicalPlacementMapJSON: String(decoding: try ControlPlaneCanonicalJSON.encode(map), as: UTF8.self))
        let identity = RuntimeServiceIdentity(projectName: "replica", serviceName: "web")
        let identifier = RuntimeManagedResourceIdentity.resourceIdentifier(for: identity)
        let node = try LifecyclePlanNode(
            key: "create-web", action: .create, serviceName: "web", resourceIdentifier: identifier,
            resourceUUID: resource.uuidString.lowercased(), resourceGeneration: 1, fencingToken: fence.uuidString.lowercased(),
            clusterPlacement: .init(nodeUUID: nodeID, placementID: placementID, epoch: 1)
        )
        let offer = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: project, generation: 1, fencingToken: fence, inputs: inputs)
        let plan = try LifecyclePlan(
            command: .up, projectID: "project-replica", projectName: "replica", projectResourceUUID: project.uuidString.lowercased(),
            projectGeneration: 1, providerID: .appleContainerCLI, providerGeneration: 1, manifestSHA256: inputs.manifestSHA256,
            observationSHA256: String(repeating: "a", count: 64), capabilitySHA256: String(repeating: "b", count: 64), nodes: [node],
            clusterScope: .init(nodeUUID: nodeID, assignmentGeneration: 1, placementMapSHA256: inputs.placementMapSHA256,
                                fencingToken: fence, operationUUID: operation, remoteGates: [])
        )
        let binding = try offer.confirmed(nodePlanSHA256: plan.planSHA256)
        let intent = try LifecycleSagaExecutor.acceptedWorkerIntent(plan)
        let journal = ClusterInitialUpJournal(store: store)
        if let worker {
            XCTAssertEqual(try ClusterWorkerAssignmentJournal(store: store).accept(
                binding, inputs: inputs, operationUUID: operation, authority: worker, intent: intent
            ), .accepted)
        } else if let control {
            try ClusterControlCapacitySampler(store: store).sample()
            let row = try XCTUnwrap(ClusterNodeRepository(store: store).load(nameOrUUID: nodeID.uuidString))
            let pin = ClusterNodeRepository.PlacementPin(name: row.name, metadataDigest: try XCTUnwrap(row.placementMetadataDigest()),
                                                        report: try XCTUnwrap(row.capacity))
            let path = root.appendingPathComponent("hostwright.yaml").path
            _ = try journal.begin(operation: operation, project: project, planSHA256: plan.planSHA256, inputs: inputs,
                options: .init(authority: control, subject: "operator", timeoutSeconds: 30, parallelism: 1, controlManifestPath: path),
                assignments: [nodeID: binding], placementPins: [nodeID: pin], authority: control)
            try journal.stageControlUpIntent(intent, binding: binding, operation: operation, authority: control, manifestPath: path)
        }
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
        if let control {
            try journal.record(operation: operation, project: project, node: nodeID, outcome: .init(status: .executed), authority: control)
        }

        let evidence = RuntimeInventoryOwnershipEvidence(
            resourceUUID: resource.uuidString.lowercased(), projectUUID: project.uuidString.lowercased(),
            resourceGeneration: 1, projectGeneration: 1, providerID: .appleContainerCLI, providerGeneration: 1,
            fencingToken: fence.uuidString.lowercased()
        )
        let originalInstance = UUID()
        let created = "2026-07-26T23:10:00Z"
        let originalLifetime = try XCTUnwrap(RuntimeContainerTimestamps(createdAt: created))
        let replacementLifetime = try XCTUnwrap(RuntimeContainerTimestamps(createdAt: "2026-07-26T23:10:00.123456Z"))
        let recorded = try inventory(identifier: identifier, runtimeID: usesConfiguredName ? identifier : originalInstance.uuidString.lowercased(),
            identity: identity, evidence: evidence, timestamps: usesConfiguredName ? originalLifetime : nil)
        let replacement = try inventory(identifier: identifier, runtimeID: usesConfiguredName ? identifier : UUID().uuidString.lowercased(),
            identity: identity, evidence: evidence, timestamps: usesConfiguredName ? replacementLifetime : nil)
        let adapter = ReplicaReadAdapter(snapshot: recorded, replacement: replacement) {
            try store.withValidatedConnection { connection in
                try connection.run("UPDATE ownership_records SET fencing_token = ? WHERE resource_uuid = ?",
                    bindings: [.text(UUID().uuidString.lowercased()), .text(resource.uuidString.lowercased())])
            }
        }
        let reader = ClusterAssignedReadinessCollection(store: store, runtime: { _ in adapter })
        let target = try ClusterDependencyTarget(projectUUID: project, nodeUUID: nodeID,
            placementID: placementID, placementEpoch: 1, assignmentGeneration: binding.generation)

        let controlStatus = try control.flatMap { try journal.projectStatus(project: project, authority: $0) }
        let samples: [ClusterReplicaObservation]
        if let worker {
            samples = try await reader.observeReplicas([target], binding: binding, operationUUID: operation, authority: worker)
        } else {
            samples = try await reader.observeControlReplicas([target], expected: XCTUnwrap(controlStatus),
                                                             authority: XCTUnwrap(control), authorize: {})
        }
        let observed = try XCTUnwrap(samples.first?.observation)
        XCTAssertEqual(observed.lifecycle, .running)
        XCTAssertEqual(observed.resourceUUID, resource)
        XCTAssertEqual(observed.runtimeInstanceUUID, usesConfiguredName ? nil : originalInstance)
        func log() async throws -> ClusterReplicaLogRead {
            if let worker {
                return try await reader.replicaLogs(target, binding: binding, operationUUID: operation, lineLimit: 1, authority: worker)
            }
            return try await reader.controlReplicaLogs(target, expected: XCTUnwrap(controlStatus), lineLimit: 1,
                                                       authority: XCTUnwrap(control), authorize: {})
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
        identifier: String, runtimeID: String, identity: RuntimeServiceIdentity, evidence: RuntimeInventoryOwnershipEvidence,
        timestamps: RuntimeContainerTimestamps? = nil
    ) throws -> RuntimeInventory {
        let container = RuntimeInventoryContainer(
            runtimeID: runtimeID, name: identifier, imageReference: "local/web:latest", lifecycle: .running,
            health: .init(availability: .notConfigured),
            labels: RuntimeManagedResourceIdentity.labels(for: identity).map { .init(key: $0.key, value: $0.value) },
            ownership: evidence, timestamps: timestamps, initConfiguration: .init(executable: "/bin/sh", arguments: [], environment: []),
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
