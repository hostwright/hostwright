import Foundation
@testable import HostwrightCLI
import HostwrightCore
import HostwrightManifest
import HostwrightReconciler
import HostwrightRuntime
@testable import HostwrightState
import HostwrightStorage
import XCTest

extension StorageLifecycleCoordinatorTests {
    func testClusterStorageReusesTheExactLegacyVolumeAfterControlBootstrap() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let providerRoot = root.appendingPathComponent("provider", isDirectory: true)
        let provider = try LocalStorageProvider(rootURL: providerRoot, totalCapacityBytes: 16 * 1_024 * 1_024)
        let store = SQLiteStateStore(path: root.appendingPathComponent("state.sqlite3").path)
        try store.migrate()
        let first = try fixture(capacity: "1MiB", command: .up, providerRoot: providerRoot)
        let environment = testEnvironment(provider: provider, providerRoot: providerRoot)
        let original = try await StorageLifecycleCoordinator.reconcileNamedVolumes(
            manifest: first.manifest, preparation: first.preparation, compiled: first.compiled,
            planSHA256: first.compiled.plan.planSHA256, timeoutSeconds: 30, store: store, environment: environment
        )
        let originalVolume = try XCTUnwrap(original.volumesByName["data"])
        XCTAssertEqual(originalVolume.topologyNodeID, ClusterVolumeTopologyRepository.legacyNodeID)

        let control = try enrollStorageControl(store: store)
        let ownership = ClusterVolumeTopologyRepository(store: store)
        XCTAssertEqual(try ownership.owners(
            projectUUID: XCTUnwrap(UUID(uuidString: first.preparation.projectResourceUUID)),
            localProjectID: first.preparation.projectID, volumes: ["data"]
        ), ["data": control])
        let replay = try await StorageLifecycleCoordinator.reconcileNamedVolumes(
            manifest: first.manifest, preparation: first.preparation, compiled: first.compiled,
            planSHA256: first.compiled.plan.planSHA256, timeoutSeconds: 30, store: store, environment: environment
        )
        XCTAssertEqual(replay.volumesByName["data"], originalVolume)
        XCTAssertTrue(replay.newlyAttachedIDs.isEmpty)
    }

    func testConfirmedWorkerRefusesToAdoptAnExistingStandaloneVolume() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let providerRoot = root.appendingPathComponent("provider", isDirectory: true)
        let provider = try LocalStorageProvider(rootURL: providerRoot, totalCapacityBytes: 16 * 1_024 * 1_024)
        let store = SQLiteStateStore(path: root.appendingPathComponent("state.sqlite3").path)
        try store.migrate()
        let first = try fixture(capacity: "1MiB", command: .up, providerRoot: providerRoot)
        let environment = testEnvironment(provider: provider, providerRoot: providerRoot)
        let original = try await StorageLifecycleCoordinator.reconcileNamedVolumes(
            manifest: first.manifest, preparation: first.preparation, compiled: first.compiled,
            planSHA256: first.compiled.plan.planSHA256, timeoutSeconds: 30, store: store, environment: environment
        )
        let volume = try XCTUnwrap(original.volumesByName["data"])
        XCTAssertEqual(volume.topologyNodeID, ClusterVolumeTopologyRepository.legacyNodeID)
        let state = StorageStateRepository(store: store)
        let attachments = try state.loadAttachments(volumeID: volume.id)
        XCTAssertEqual(attachments.count, 1)
        let retained = URL(fileURLWithPath: try XCTUnwrap(first.sources["data"])).appendingPathComponent("retained")
        let contents = Data("legacy contents".utf8)
        try contents.write(to: retained)

        let worker = UUID()
        let control = UUID()
        let cluster = UUID()
        let ca = String(repeating: "a", count: 64)
        try store.withValidatedConnection {
            try $0.run("""
                INSERT INTO cluster_membership (singleton, cluster_uuid, node_uuid, control_node_uuid, ca_certificate_sha256,
                    certificate_generation, membership_epoch) VALUES (1, ?, ?, ?, ?, 1, 1)
                """, bindings: [.text(cluster.uuidString.lowercased()), .text(worker.uuidString.lowercased()),
                    .text(control.uuidString.lowercased()), .text(ca)])
        }
        let authority = try ClusterWorkerAssignmentAuthority(
            clusterUUID: cluster, nodeUUID: worker, controlNodeUUID: control, caSHA256: ca,
            certificateGeneration: 1, membershipEpoch: 1, controlRelease: HostwrightIdentity.version,
            expiresAt: Date().addingTimeInterval(60)
        )
        let project = try XCTUnwrap(UUID(uuidString: first.preparation.projectResourceUUID))
        let placement = ClusterPlacementMap(projectUUID: project, replicas: [
            .init(serviceName: "api", replicaIndex: 0, nodeUUID: worker, epoch: 1)
        ])
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var workerManifest = first.manifest
        let requests = HostwrightResourceSet(cpus: 1, memory: "256MiB")
        workerManifest.services[0].resources = HostwrightResources(requests: requests, limits: requests)
        let inputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: ManifestCanonicalEncoder.encode(workerManifest),
            canonicalPlacementMapJSON: String(decoding: encoder.encode(placement), as: UTF8.self))
        let operation = UUID()
        let offer = try ClusterAssignmentOffer(
            assignmentUUID: UUID(), projectUUID: project, generation: 1, fencingToken: UUID(), inputs: inputs
        )
        let standalone = first.compiled.plan
        let plan = try LifecyclePlan(
            command: .up, projectID: standalone.projectID, projectName: standalone.projectName,
            projectResourceUUID: standalone.projectResourceUUID, projectGeneration: standalone.projectGeneration,
            providerID: standalone.providerID, providerGeneration: standalone.providerGeneration,
            manifestSHA256: inputs.manifestSHA256, observationSHA256: standalone.observationSHA256,
            capabilitySHA256: standalone.capabilitySHA256, nodes: [],
            clusterScope: .init(nodeUUID: worker, assignmentGeneration: 1, placementMapSHA256: inputs.placementMapSHA256,
                                fencingToken: offer.fencingToken, operationUUID: operation, remoteGates: [])
        )
        let compiled = LifecycleCompiledCommand(plan: plan, desiredServicesByNodeKey: [:], localImageRequirements: [])
        let journal = ClusterWorkerAssignmentJournal(store: store)
        let binding = try offer.confirmed(nodePlanSHA256: plan.planSHA256)
        XCTAssertEqual(try journal.accept(binding, inputs: inputs, operationUUID: operation, authority: authority), .accepted)
        let assignment = try XCTUnwrap(journal.current(project: project))
        do {
            _ = try await StorageLifecycleCoordinator.reconcileNamedVolumes(
                manifest: workerManifest, preparation: first.preparation, compiled: compiled,
                planSHA256: plan.planSHA256, timeoutSeconds: 30, store: store, environment: environment,
                cluster: .init(assignment: assignment, authority: .worker(authority))
            )
            XCTFail("A confirmed worker assignment must refuse a standalone volume even for the same project.")
        } catch let error as HostwrightDiagnostic {
            XCTAssertEqual(error.code, .storageConflict)
            XCTAssertTrue(error.message.contains("belongs to a different node"))
        }
        XCTAssertEqual(try state.loadVolumes(projectID: first.preparation.projectID), [volume])
        XCTAssertEqual(try state.loadAttachments(volumeID: volume.id), attachments)
        XCTAssertEqual(try Data(contentsOf: retained), contents)
    }

    func testNativeHelperRecognizesOnlyTheCoordinatorsAttachedVolume() async throws {
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".native-storage-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let providerRoot = root.appendingPathComponent("provider", isDirectory: true)
        let provider = try LocalStorageProvider(rootURL: providerRoot)
        let store = SQLiteStateStore(path: root.appendingPathComponent("state.sqlite3").path)
        let control = try enrollStorageControl(store: store)
        let first = try fixture(capacity: "1MiB", command: .up, providerRoot: providerRoot)
        let plan = first.compiled.plan
        let node = try XCTUnwrap(plan.nodes.first)
        let context = RuntimeMutationContext(
            providerID: .appleContainerization, capabilitySHA256: plan.capabilitySHA256,
            operationID: UUID().uuidString.lowercased(), resourceUUID: node.resourceUUID,
            resourceGeneration: node.resourceGeneration, projectResourceUUID: plan.projectResourceUUID,
            projectGeneration: plan.projectGeneration, providerGeneration: plan.providerGeneration,
            fencingToken: node.fencingToken, clusterNodeUUID: control
        )
        let service = try XCTUnwrap(first.compiled.desiredServicesByNodeKey[node.key])
        let mount = try XCTUnwrap(service.mounts.first)
        let request = RuntimeInventoryMount(source: mount.source, target: mount.target, kind: .volume, access: .readWrite)
        XCTAssertThrowsError(try ContainerVolumeLease(mounts: [request], context: context, root: providerRoot))
        let result = try await StorageLifecycleCoordinator.reconcileNamedVolumes(
            manifest: first.manifest, preparation: first.preparation, compiled: first.compiled,
            planSHA256: plan.planSHA256, timeoutSeconds: 30, store: store,
            environment: testEnvironment(provider: provider, providerRoot: providerRoot)
        )
        XCTAssertEqual(result.newlyAttachedIDs.count, 1)
        let lease = try ContainerVolumeLease(mounts: [request], context: context, root: providerRoot)
        try lease.revalidate()
        XCTAssertEqual(lease.bindings.count, 1)
    }

    func testClusterStorageCreatesAndAttachesUsingTheControlNodeUUID() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let providerRoot = root.appendingPathComponent("provider", isDirectory: true)
        let provider = try LocalStorageProvider(rootURL: providerRoot, totalCapacityBytes: 16 * 1_024 * 1_024)
        let store = SQLiteStateStore(path: root.appendingPathComponent("state.sqlite3").path)
        let control = try enrollStorageControl(store: store)
        let first = try fixture(capacity: "1MiB", command: .up, providerRoot: providerRoot)
        let environment = testEnvironment(provider: provider, providerRoot: providerRoot)
        let result = try await StorageLifecycleCoordinator.reconcileNamedVolumes(
            manifest: first.manifest, preparation: first.preparation, compiled: first.compiled,
            planSHA256: first.compiled.plan.planSHA256, timeoutSeconds: 30, store: store, environment: environment
        )
        let volume = try XCTUnwrap(result.volumesByName["data"])
        XCTAssertEqual(volume.topologyNodeID, control.uuidString.lowercased())
        let attachment = try XCTUnwrap(StorageStateRepository(store: store).loadAttachments(volumeID: volume.id).first)
        XCTAssertEqual(attachment.nodeID, control.uuidString.lowercased())
        XCTAssertEqual(attachment.nodeUUID, attachment.nodeID)
        let replayed = try await StorageLifecycleCoordinator.reconcileNamedVolumes(
            manifest: first.manifest, preparation: first.preparation, compiled: first.compiled,
            planSHA256: first.compiled.plan.planSHA256, timeoutSeconds: 30, store: store, environment: environment
        )
        XCTAssertEqual(replayed.volumesByName["data"], volume)
        XCTAssertTrue(replayed.newlyAttachedIDs.isEmpty)
    }

    func testClusterStorageRefusesWorkerOwnedVolumeBeforeLocalProviderEffects() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let providerRoot = root.appendingPathComponent("provider", isDirectory: true)
        let provider = try LocalStorageProvider(rootURL: providerRoot, totalCapacityBytes: 16 * 1_024 * 1_024)
        let store = SQLiteStateStore(path: root.appendingPathComponent("state.sqlite3").path)
        let worker = UUID()
        let control = try enrollStorageControl(store: store, worker: worker)
        let first = try fixture(capacity: "1MiB", command: .up, providerRoot: providerRoot)
        let project = try XCTUnwrap(UUID(uuidString: first.preparation.projectResourceUUID))
        try store.withValidatedConnection { connection in
            try connection.transaction {
                try ClusterVolumeTopologyRepository.bind(
                    ["data": worker], projectUUID: project, localProjectID: first.preparation.projectID, on: connection
                )
            }
            XCTAssertThrowsError(try connection.transaction {
                try ClusterVolumeTopologyRepository.bind(
                    ["cache": control, "data": control], projectUUID: project,
                    localProjectID: first.preparation.projectID, on: connection
                )
            })
        }
        XCTAssertEqual(try ClusterVolumeTopologyRepository(store: store).owners(
            projectUUID: project, localProjectID: first.preparation.projectID, volumes: ["cache", "data"]
        ), ["data": worker])

        do {
            _ = try await StorageLifecycleCoordinator.reconcileNamedVolumes(
                manifest: first.manifest, preparation: first.preparation, compiled: first.compiled,
                planSHA256: first.compiled.plan.planSHA256, timeoutSeconds: 30, store: store,
                environment: testEnvironment(provider: provider, providerRoot: providerRoot)
            )
            XCTFail("A worker-owned volume must remain on its original node")
        } catch {
            XCTAssertTrue(String(describing: error).contains("belongs to a worker"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(first.sources["data"])))
        XCTAssertTrue(try StorageStateRepository(store: store).loadVolumes(projectID: first.preparation.projectID).isEmpty)
    }

    func testVolumeBindingRejectsExpiredAndStaleEnrollmentWithoutMovingExistingOwnership() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SQLiteStateStore(path: root.appendingPathComponent("state.sqlite3").path)
        let worker = UUID()
        let control = try enrollStorageControl(store: store, worker: worker)
        let project = UUID()
        let projectID = "project-topology"
        let now = Date()
        let expiry = try XCTUnwrap(ClusterNodeRepository.milliseconds(now.addingTimeInterval(60)))
        try store.withValidatedConnection { connection in
            try connection.run(
                "UPDATE cluster_nodes SET leaf_expires_at_ms = ? WHERE node_uuid = ?",
                bindings: [.int64(expiry), .text(worker.uuidString.lowercased())]
            )
            try connection.transaction {
                try ClusterVolumeTopologyRepository.bind(
                    ["data": worker], projectUUID: project, localProjectID: projectID, on: connection, now: now
                )
            }
            XCTAssertThrowsError(try connection.transaction {
                try ClusterVolumeTopologyRepository.bind(
                    ["expired": worker], projectUUID: project, localProjectID: projectID, on: connection,
                    now: now.addingTimeInterval(61)
                )
            }) {
                XCTAssertEqual($0 as? ClusterVolumeTopologyError, .invalidBinding)
            }
            try connection.run("UPDATE cluster_identity SET certificate_generation = 2 WHERE singleton = 1")
            try connection.run("UPDATE cluster_nodes SET certificate_generation = 2 WHERE role = 'control'")
            XCTAssertThrowsError(try connection.transaction {
                try ClusterVolumeTopologyRepository.bind(
                    ["cache": control, "stale": worker], projectUUID: project, localProjectID: projectID, on: connection, now: now
                )
            }) {
                XCTAssertEqual($0 as? ClusterVolumeTopologyError, .invalidBinding)
            }
            XCTAssertThrowsError(try connection.transaction {
                try ClusterVolumeTopologyRepository.bind(
                    ["data": control], projectUUID: project, localProjectID: projectID, on: connection, now: now
                )
            }) {
                XCTAssertEqual($0 as? ClusterVolumeTopologyError, .conflictingBinding(volume: "data"))
            }
        }
        XCTAssertEqual(try ClusterVolumeTopologyRepository(store: store).owners(
            projectUUID: project, localProjectID: projectID, volumes: ["data", "cache", "expired", "stale"]
        ), ["data": worker])
    }

    private func enrollStorageControl(store: SQLiteStateStore, worker: UUID? = nil) throws -> UUID {
        let control = UUID()
        try store.migrate()
        try store.withValidatedConnection { connection in
            try connection.transaction {
                try connection.run(
                    """
                    INSERT INTO cluster_identity (
                        singleton, cluster_uuid, control_node_uuid, membership_epoch,
                        ca_certificate_der_base64, ca_certificate_sha256, certificate_generation
                    ) VALUES (1, ?, ?, 1, 'Y2E=', ?, 1)
                    """,
                    bindings: [.text(UUID().uuidString.lowercased()), .text(control.uuidString.lowercased()),
                               .text(String(repeating: "a", count: 64))]
                )
                try connection.run(
                    """
                    INSERT INTO cluster_nodes (node_uuid, name, role, condition, versions_json, certificate_generation)
                    VALUES (?, 'control', 'control', 'Ready', '{}', 1)
                    """,
                    bindings: [.text(control.uuidString.lowercased())]
                )
                if let worker {
                    try connection.run(
                        """
                        INSERT INTO cluster_nodes (node_uuid, name, address, condition, versions_json, certificate_generation,
                            leaf_expires_at_ms, server_certificate_sha256, client_certificate_sha256)
                        VALUES (?, 'worker', 'worker.local:8443', 'Ready', '{}', 1, ?, ?, ?)
                        """,
                        bindings: [.text(worker.uuidString.lowercased()),
                                   .int64(try XCTUnwrap(ClusterNodeRepository.milliseconds(Date().addingTimeInterval(300)))),
                                   .text(String(repeating: "b", count: 64)), .text(String(repeating: "c", count: 64))]
                    )
                }
            }
        }
        return control
    }
}
