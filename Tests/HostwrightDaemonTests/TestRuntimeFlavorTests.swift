import Foundation
import HostwrightRuntime
import XCTest

#if HOSTWRIGHT_TEST_RUNTIME
import CryptoKit
import HostwrightCLI
import HostwrightCore
import HostwrightDaemonCore
import HostwrightCluster
import HostwrightManifest
import HostwrightPolicy
import HostwrightReconciler
import HostwrightStorage
@testable import HostwrightDaemon
@testable import HostwrightState
#endif

final class TestRuntimeFlavorTests: XCTestCase {
    func testNormalProviderCatalogStaysClosed() {
        XCTAssertEqual(RuntimeProviderID.knownValues, [.appleContainerCLI, .appleContainerization])
    }

    #if HOSTWRIGHT_TEST_RUNTIME
    func testFlaggedWorkerPreparesAssignedNamedVolumeInsideItsNodeHome() async throws {
        let home = try makeNodeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let node = try HostwrightTestRuntimeCommand.node(arguments: nodeArguments(home, iterations: 1) + [
            "--role", "worker", "--cluster-bind-interface", "lo0", "--cluster-bind-address", "127.0.0.1",
            "--cluster-bind-port", "8443", "--cluster-allow-peer", "127.0.0.1/32",
        ])
        let store = SQLiteStateStore(configuration: node.configuration.stateStoreConfiguration)
        try store.migrate()
        let worker = UUID()
        let control = UUID()
        let cluster = UUID()
        let project = UUID()
        let operation = UUID()
        let authoritySHA256 = String(repeating: "c", count: 64)
        try store.withValidatedConnection {
            try $0.run("""
                INSERT INTO cluster_membership (singleton, cluster_uuid, node_uuid, control_node_uuid, ca_certificate_sha256,
                    certificate_generation, membership_epoch) VALUES (1, ?, ?, ?, ?, 1, 1)
                """, bindings: [cluster, worker, control].map { .text($0.uuidString.lowercased()) } + [.text(authoritySHA256)])
        }
        let authority = try ClusterWorkerAssignmentAuthority(clusterUUID: cluster, nodeUUID: worker, controlNodeUUID: control,
            caSHA256: authoritySHA256, certificateGeneration: 1, membershipEpoch: 1, controlRelease: HostwrightIdentity.version,
            expiresAt: Date().addingTimeInterval(60))
        let digest = String(repeating: "a", count: 64)
        let manifest = try ManifestCanonicalEncoder.encode(ManifestValidator.validated("""
            version: 3
            project: volume-rehearsal
            volumes:
              data: {capacity: 2MiB}
            services:
              queue:
                image: registry.invalid/queue@sha256:\(digest)
                volumes: ["data:/data"]
                resources:
                  requests: {cpus: 1, memory: 512MiB}
                  limits: {cpus: 1, memory: 512MiB}
            """))
        let placements = ClusterPlacementMap(projectUUID: project, replicas: [
            .init(serviceName: "queue", replicaIndex: 0, nodeUUID: worker, epoch: 1),
        ])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let inputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: manifest,
            canonicalPlacementMapJSON: String(decoding: encoder.encode(placements), as: UTF8.self))
        let offer = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: project, generation: 1,
            fencingToken: UUID(), inputs: inputs)
        let request = try ClusterWorkerPlanSliceRequest(targetNodeUUID: worker, operationUUID: operation, offer: offer,
                command: .up, timeoutSeconds: 20, parallelism: 1, assignmentGenerations: [worker: 1])
        let preview = LifecycleCLIOptions(command: .up, stateDatabasePath: store.path, dryRun: true,
                                          timeoutSeconds: request.timeoutSeconds, parallelism: request.parallelism)
        let plan = try ClusterWorkerLifecyclePlanning(environment: node.environment).preview(options: preview, offer: offer,
            operationUUID: operation, assignmentGenerations: request.assignmentGenerations, authority: authority)
        XCTAssertTrue(try store.storage.loadVolumes(projectID: plan.projectID).isEmpty)
        let create = try XCTUnwrap(plan.nodes.first { $0.action == .create })
        let desired = try LifecycleRevisionCodec.decodeRedactedDesiredJSON(create.desiredSpecificationJSONRedacted)
        let mount = try XCTUnwrap(desired.mounts.first)
        XCTAssertEqual(mount.target, "/data")
        XCTAssertTrue(mount.source.hasPrefix(home.appendingPathComponent("storage").path + "/"))
        let volumeID = try XCTUnwrap(UUID(uuidString: URL(fileURLWithPath: mount.source).deletingLastPathComponent().lastPathComponent))
        let provider = try StorageProviderClient(provider: await node.environment.storageProvider())
        let context = StorageProviderMutationContext(projectUUID: project, projectGeneration: 1, resourceUUID: volumeID,
            resourceGeneration: 1, fencingToken: offer.fencingToken)
        let result = try await provider.invoke(operation: .create, mutationContext: context, idempotencyKey: digest,
            payload: LocalStorageCreatePayload(name: "data", capacityBytes: 2 * 1_024 * 1_024, retention: .retain),
            result: LocalStorageMutationResult.self)
        XCTAssertEqual(result.volume?.dataPath, mount.source)
        XCTAssertTrue(FileManager.default.fileExists(atPath: mount.source))
    }

    func testFlaggedDaemonReconcilesAndReopensItsNodeHomeWithoutContainerTools() async throws {
        let home = try makeNodeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let arguments = try nodeArguments(home, iterations: 2)
        let node = try HostwrightTestRuntimeCommand.node(arguments: arguments)
        let store = SQLiteStateStore(configuration: node.configuration.stateStoreConfiguration)
        try store.migrate()
        let runtime = node.runtime
        let manifest = try String(contentsOfFile: node.configuration.configPath, encoding: .utf8)
        try seedDaemonSchedulerAuthority(
            databasePath: node.configuration.stateDatabasePath,
            manifestText: manifest,
            manifestPath: node.configuration.configPath
        )
        let result = await node.run(shutdownToken: DaemonShutdownToken(), controlServiceFactory: nil)
        guard result.exitCode == 0, result.standardOutput.contains("Successful: 2"),
              result.standardOutput.contains("Failed: 0") else {
            let diagnostics = try store.events.loadAll().map(\.message).joined(separator: "\n")
            XCTFail(result.standardOutput + result.standardError + diagnostics)
            return
        }

        let actions = try await runtime.recordedActions()
        XCTAssertEqual(actions.filter { $0.kind == "create" }.map(\.service).sorted(), ["api", "web"])
        XCTAssertEqual(actions.filter { $0.kind == "start" }.map(\.service).sorted(), ["api", "web"])
        XCTAssertEqual(actions.count, 4)
        let metadata = await runtime.metadata()
        XCTAssertEqual(metadata.runtimeName, "hostwright-test-recording-v1")
        XCTAssertNil(RuntimeProviderCompatibility.mutationIncompatibility(metadata))

        let reopened = try HostwrightTestRuntimeCommand.node(arguments: arguments)
        let restarted = await reopened.run(shutdownToken: DaemonShutdownToken(), controlServiceFactory: nil)
        XCTAssertEqual(restarted.exitCode, 0, restarted.standardError)
        XCTAssertTrue(restarted.standardOutput.contains("Successful: 2"), restarted.standardOutput)
        let afterRestart = try await runtime.recordedActions()
        XCTAssertEqual(afterRestart, actions)

        let down = ["down", node.configuration.configPath, "--output", "json"]
        let plan = await runLifecycleCommand(down + ["--dry-run"], environment: node.environment)
        XCTAssertEqual(plan.exitCode, 0, plan.standardError)
        let envelope = try JSONDecoder().decode(PlanOutput.self, from: Data(plan.standardOutput.utf8))
        let resultDown = await runLifecycleCommand(
            down + ["--confirm-plan", envelope.planSHA256], environment: node.environment
        )
        XCTAssertEqual(resultDown.exitCode, 0, resultDown.standardError + resultDown.standardOutput)
        let observed = try await runtime.observe(
            desiredState: DesiredRuntimeState(projectName: "rehearsal", services: [])
        )
        XCTAssertEqual(observed.services.count, 2)
        XCTAssertTrue(observed.services.allSatisfy { $0.lifecycleState == .stopped })
        let afterDown = try await runtime.recordedActions()
        XCTAssertEqual(afterDown.filter { $0.kind == "stop" }.map(\.service).sorted(), ["api", "web"])

        let secondHome = try makeNodeHome()
        defer { try? FileManager.default.removeItem(at: secondHome) }
        let second = HostwrightTestRecordingRuntime(homeDirectory: secondHome)
        let secondActions = try await second.recordedActions()
        XCTAssertTrue(secondActions.isEmpty)
    }

    func testFlaggedDaemonRequiresDedicatedForegroundNodeAndRejectsStateOverrides() throws {
        let home = try makeNodeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let arguments = try nodeArguments(home, iterations: 1)
        let service = try runDaemon(
            arguments: ["--test-runtime"] + arguments.map { $0 == "--foreground" ? "--service" : $0 }
        )
        XCTAssertEqual(service.status, 64, service.output)
        let override = try runDaemon(
            arguments: ["--test-runtime"] + arguments + ["--state-db", "/unused/state.sqlite"]
        )
        XCTAssertEqual(override.status, 64, override.output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent("support").path))
    }

    func testRecordingMutationRequiresConfirmationAndCurrentActivationAuthority() async throws {
        let home = try makeNodeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = HostwrightTestRecordingRuntime(homeDirectory: home)
        let identity = RuntimeServiceIdentity(projectName: "rehearsal", serviceName: "api")
        let desired = DesiredRuntimeService(identity: identity, image: "registry.invalid/api@sha256:" + String(repeating: "a", count: 64))
        let action = PlannedRuntimeAction(
            kind: .create, identity: identity, resourceIdentifier: identity.managedResourceIdentifier,
            isDestructive: false, summary: "test create", desiredService: desired
        )
        do {
            _ = try await runtime.execute(action, confirmation: nil)
            XCTFail("Recording mutation accepted no confirmation.")
        } catch RuntimeAdapterError.mutationUnavailableByPolicy {}
        do {
            _ = try await RuntimeActivationAuthority.$validator.withValue({ throw StaleFence.rejected }) {
                try await runtime.execute(action, confirmation: RuntimeMutationConfirmation(confirmed: true, reason: "test"))
            }
            XCTFail("Recording mutation accepted a stale activation authority.")
        } catch is RuntimeActivationAuthorityRejection {}
        let actions = try await runtime.recordedActions()
        XCTAssertTrue(actions.isEmpty)
    }

    func testRecordingRetirementRequiresExactInactiveInstance() async throws {
        let home = try makeNodeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = HostwrightTestRecordingRuntime(homeDirectory: home, useLifecycleBinding: true)
        let capability = try await runtime.capabilitySnapshot()
        let identity = RuntimeServiceIdentity(projectName: "rehearsal", serviceName: "api")
        let desired = DesiredRuntimeService(
            identity: identity, image: "registry.invalid/api@sha256:" + String(repeating: "a", count: 64)
        )
        let resource = UUID().uuidString.lowercased()
        let project = UUID().uuidString.lowercased()
        let sourceFence = UUID().uuidString.lowercased()
        let newFence = UUID().uuidString.lowercased()
        func execute(
            _ kind: PlannedRuntimeActionKind, fence: String, witness: RuntimeStopWitness? = nil
        ) async throws {
            let context = RuntimeMutationContext(
                providerID: .appleContainerCLI, capabilitySHA256: capability.canonicalSHA256,
                operationID: "recorded retirement", resourceUUID: resource, resourceGeneration: 1,
                projectResourceUUID: project, projectGeneration: 1, providerGeneration: 1, fencingToken: fence
            )
            let action = PlannedRuntimeAction(
                kind: kind, identity: identity, resourceIdentifier: identity.managedResourceIdentifier,
                isDestructive: kind == .stop || kind == .remove, stopWitness: witness,
                summary: "Recorded retirement", desiredService: desired
            )
            _ = try await runtime.execute(action, confirmation: .init(confirmed: true, reason: "Test", context: context))
        }
        try await execute(.create, fence: sourceFence)
        try await execute(.start, fence: sourceFence)
        let running = try await runtime.inventory()
        let instance = try XCTUnwrap(running.containers.first?.runtimeID)
        XCTAssertFalse(running.authority.allowsExactClusterStopInventory(provider: .appleContainerCLI, allowRecording: false))
        XCTAssertTrue(running.authority.allowsExactClusterStopInventory(provider: .appleContainerCLI, allowRecording: true))
        let witness = RuntimeStopWitness(runtimeInstanceID: instance, sourceFencingToken: sourceFence)
        do {
            try await execute(.remove, fence: sourceFence, witness: witness)
            XCTFail("Retired a running instance.")
        } catch RuntimeAdapterError.mutationUnavailableByPolicy {}
        let wrong = RuntimeStopWitness(runtimeInstanceID: UUID().uuidString.lowercased(), sourceFencingToken: sourceFence)
        do {
            try await execute(.stop, fence: newFence, witness: wrong)
            XCTFail("Stopped a different instance.")
        } catch RuntimeAdapterError.mutationUnavailableByPolicy {}
        try await execute(.stop, fence: newFence, witness: witness)
        do {
            try await execute(.remove, fence: sourceFence, witness: witness)
            XCTFail("Retired with the old fence.")
        } catch RuntimeAdapterError.mutationUnavailableByPolicy {}
        try await execute(.remove, fence: newFence, witness: witness)
        let final = try await runtime.inventory()
        XCTAssertTrue(final.containers.isEmpty)
        let actions = try await runtime.recordedActions()
        XCTAssertEqual(actions.map(\.kind), ["create", "start", "stop", "remove"])
    }

    func testFlaggedWorkerLoopDoesNotStartTheProductionNetworkHelper() async throws {
        let home = try makeNodeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let node = try HostwrightTestRuntimeCommand.node(arguments: nodeArguments(home, iterations: 1) + [
            "--role", "worker", "--cluster-bind-interface", "lo0", "--cluster-bind-address", "127.0.0.1",
            "--cluster-bind-port", "8443", "--cluster-allow-peer", "127.0.0.1/32",
        ])
        let store = SQLiteStateStore(configuration: node.configuration.stateStoreConfiguration)
        try store.migrate()
        let manifest = try String(contentsOfFile: node.configuration.configPath, encoding: .utf8)
        try seedDaemonSchedulerAuthority(
            databasePath: node.configuration.stateDatabasePath,
            manifestText: manifest,
            manifestPath: node.configuration.configPath
        )

        let result = await node.run(shutdownToken: DaemonShutdownToken(), controlServiceFactory: nil)
        XCTAssertEqual(result.exitCode, 0, result.standardError)
        let events = try store.events.loadAll()
        XCTAssertTrue(result.standardOutput.contains("Successful: 1"), result.standardOutput + events.map(\.message).joined(separator: "\n"))
        let actions = try await node.runtime.recordedActions()
        XCTAssertEqual(actions.map(\.kind).sorted(), ["create", "create", "start", "start"])
        let resolution = try XCTUnwrap(node.configuration.stateStoreConfiguration.localPathResolution)
        let helperDirectory = URL(fileURLWithPath: resolution.layout.runtimeDirectory).appendingPathComponent("network-helper")
        XCTAssertFalse(FileManager.default.fileExists(atPath: helperDirectory.path))
        XCTAssertFalse(events.contains { $0.type == "daemon.worker.helper-unavailable" })
    }

    func testFlaggedWorkerResetStopsOnlyItsExactRecordedPlacement() async throws {
        let home = try makeNodeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let node = try HostwrightTestRuntimeCommand.node(arguments: nodeArguments(home, iterations: 1) + [
            "--role", "worker", "--cluster-bind-interface", "lo0", "--cluster-bind-address", "127.0.0.1",
            "--cluster-bind-port", "8443", "--cluster-allow-peer", "127.0.0.1/32",
        ])
        let store = SQLiteStateStore(configuration: node.configuration.stateStoreConfiguration)
        try store.migrate()
        let project = UUID()
        let worker = UUID()
        let owned = try await RecordedWorkerResetFixture.startService("api", project: project, runtime: node.runtime)
        let unrelated = try await RecordedWorkerResetFixture.startService("web", project: project, runtime: node.runtime)
        try seedRecordedPlacement(store: store, project: project, worker: worker, context: owned)
        let secret = try store.withValidatedConnection { connection in
            let rows = try connection.query(
                "SELECT assignment_uuid FROM cluster_accepted_assignments WHERE project_uuid = ?",
                bindings: [.text(project.uuidString.lowercased())]
            )
            let assignmentUUID = try XCTUnwrap((rows.first?.first ?? nil).flatMap(UUID.init(uuidString:)))
            let scope = try ClusterSecretBindingScope(assignmentUUID: assignmentUUID, projectUUID: project,
                nodeUUID: worker, workloadUUID: XCTUnwrap(UUID(uuidString: owned.resourceUUID)), generation: owned.resourceGeneration,
                serviceName: "api", name: "FIXTURE_TOKEN")
            try connection.run("""
                INSERT INTO cluster_secret_bindings (assignment_uuid, workload_uuid, generation, name, service_name, binding_uuid, phase)
                VALUES (?, ?, ?, ?, ?, ?, 'reserved')
                """, bindings: [.text(assignmentUUID.uuidString.lowercased()), .text(scope.workloadUUID.uuidString.lowercased()),
                    .int64(Int64(scope.generation)), .text(scope.name), .text(scope.serviceName), .text(scope.bindingUUID.uuidString.lowercased())])
            return scope
        }

        var environment = node.environment
        _ = HostwrightDaemonControlService.configureClusterControl(
            role: node.configuration.role, secretDeliveryEnabled: true, store: store,
            clusterKeychain: nil, links: DaemonClusterControlLinks(),
            authorization: .init(store: store, rbac: RBACAuthorizationEngine(repository: store.rbac),
                                 admission: AdmissionPolicyEngine(repository: store.admission)),
            environment: &environment
        )
        XCTAssertNil(environment.clusterWorkerSecretStorage)
        let reset = try XCTUnwrap(environment.clusterWorkerReset)
        let plan = try reset.preview()
        XCTAssertEqual(plan.targets.map(\.ownership.resourceUUID), [owned.resourceUUID])
        let confirmation = try plan.sha256()
        let repository = ClusterWorkerResetRepository(store: store)
        let pending = try repository.stageOffline(confirmation: confirmation)
        XCTAssertFalse(pending.completed)
        XCTAssertEqual(pending.planSHA256, confirmation)
        let initial = try await node.runtime.inventory()
        XCTAssertEqual(initial.authority, .testRecordingRuntimeLedger)
        XCTAssertFalse(initial.authority.isAuthoritative)
        for context in [owned, unrelated] {
            XCTAssertEqual(initial.containers.first { $0.ownership?.resourceUUID == context.resourceUUID }?.lifecycle, .running)
        }
        do {
            _ = try await ClusterWorkerReset(store: store).confirmOffline(
                planSHA256: confirmation, runtime: environment.runtimeAdapterForProvider
            )
            XCTFail("Production reset trusted the recording inventory")
        } catch ClusterWorkerResetError.cleanupIncomplete {}
        let before = try await node.runtime.recordedActions()
        XCTAssertEqual(before.map(\.kind), ["create", "start", "create", "start"])

        let command = ["node", "reset", "--confirm-plan", confirmation, "--json"]
        let pendingSecret = await runLifecycleCommand(command, environment: environment)
        XCTAssertNotEqual(pendingSecret.exitCode, 0)
        XCTAssertEqual(try repository.status(), pending)
        // The fixture has only journal records. Simulate confirmation from the isolated credential store.
        try repository.recordSecretRemoval(secret, reset: pending)
        let pendingCertificate = await runLifecycleCommand(command, environment: environment)
        XCTAssertNotEqual(pendingCertificate.exitCode, 0)
        XCTAssertEqual(try repository.status(), pending)
        try repository.recordCredentialRemoval(XCTUnwrap(repository.credentialOwners(for: pending).first), reset: pending)

        let completed = await runLifecycleCommand(command, environment: environment)
        XCTAssertEqual(completed.exitCode, 0, completed.standardError)
        let completion = try XCTUnwrap(repository.status())
        XCTAssertTrue(completion.completed)
        XCTAssertEqual(completion.id, pending.id)
        XCTAssertEqual(completion.planSHA256, confirmation)
        let replayed = await runLifecycleCommand(command, environment: environment)
        XCTAssertEqual(replayed.exitCode, 0, replayed.standardError)
        XCTAssertEqual(replayed.standardOutput, completed.standardOutput)
        XCTAssertEqual(try repository.status(), completion)
        let inventory = try await node.runtime.inventory()
        let byOwner = Dictionary(uniqueKeysWithValues: inventory.containers.compactMap { container in
            container.ownership.map { ($0.resourceUUID, container.lifecycle) }
        })
        XCTAssertEqual(byOwner[owned.resourceUUID], .stopped)
        XCTAssertEqual(byOwner[unrelated.resourceUUID], .running)
        let actions = try await node.runtime.recordedActions()
        XCTAssertEqual(Array(actions.dropLast()), before)
        let stopped = actions.filter { $0.kind == "stop" }
        XCTAssertEqual(stopped.map(\.service), ["api"])
        XCTAssertEqual(stopped.map(\.resource), plan.targets.map(\.resourceIdentifier))
        XCTAssertEqual(try store.events.loadAll().filter { $0.type == "cluster.node.reset" }.count, 1)
    }

    private func seedRecordedPlacement(
        store: SQLiteStateStore, project: UUID, worker: UUID, context: RuntimeMutationContext
    ) throws {
        let node = worker.uuidString.lowercased()
        let cluster = UUID()
        let control = UUID()
        let owner = UUID().uuidString.lowercased()
        let authorityDER = Data([1, 2, 3])
        let authority = SHA256.hash(data: authorityDER).map { String(format: "%02x", $0) }.joined()
        let digest = String(repeating: "a", count: 64)
        let client = String(repeating: "b", count: 64)
        try store.withValidatedConnection { connection in
            try connection.transaction {
                try connection.run("""
                    INSERT INTO cluster_membership (
                        singleton, cluster_uuid, node_uuid, control_node_uuid, ca_certificate_sha256,
                        certificate_generation, membership_epoch, credential_owner_uuid,
                        server_certificate_sha256, client_certificate_sha256, ca_der_base64
                    ) VALUES (1, ?, ?, ?, ?, 1, 2, ?, ?, ?, ?)
                    """, bindings: [
                        .text(cluster.uuidString.lowercased()), .text(node), .text(control.uuidString.lowercased()), .text(authority), .text(owner),
                        .text(digest), .text(client), .text(authorityDER.base64EncodedString()),
                    ])
                try connection.run("INSERT INTO cluster_worker_credential_owners VALUES (?, ?, ?, 1)", bindings: [
                    .text(owner), .text(cluster.uuidString.lowercased()), .text(node),
                ])
            }
        }
        try RecordedWorkerResetFixture.seedAcceptedPlacement(
            store: store, project: project, worker: worker, cluster: cluster, control: control,
            authority: authority, epoch: 2, context: context
        )
    }

    private func makeNodeHome() throws -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("hw-r-\(UUID().uuidString.prefix(10))", isDirectory: true)
        try FileManager.default.createDirectory(
            at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        return home
    }

    private func nodeArguments(_ home: URL, iterations: Int) throws -> [String] {
        let manifest = home.appendingPathComponent("hostwright.yaml")
        let digest = String(repeating: "a", count: 64)
        try """
            version: 3
            project: rehearsal
            imagePolicy: require-digest
            services:
              web:
                image: registry.invalid/web@sha256:\(digest)
                resources:
                  requests: {cpus: 1, memory: 512MiB}
                  limits: {cpus: 1, memory: 512MiB}
              api:
                image: registry.invalid/api@sha256:\(digest)
                resources:
                  requests: {cpus: 1, memory: 512MiB}
                  limits: {cpus: 1, memory: 512MiB}
            """.write(to: manifest, atomically: true, encoding: .utf8)
        return [
            "--node-home", home.path, "--foreground", "--config", manifest.path,
            "--max-iterations", String(iterations), "--interval", "1"
        ]
    }

    private func runLifecycleCommand(_ arguments: [String], environment: CLIEnvironment) async -> CLIRunResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: HostwrightCLI.run(arguments: arguments, environment: environment))
            }
        }
    }

    private struct PlanOutput: Decodable { let planSHA256: String }
    private enum StaleFence: Error { case rejected }
    #else
    func testDefaultDaemonRefusesRecordingRuntime() throws {
        let result = try runDaemon(arguments: ["--test-runtime", "--foreground", "--config", "/unused/manifest.yaml"])
        XCTAssertEqual(result.status, 64, result.output)
        XCTAssertTrue(result.output.contains("Unsupported argument '--test-runtime'"), result.output)
    }
    #endif

    private func runDaemon(
        arguments: [String]
    ) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
            .appendingPathComponent("hostwrightd")
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
