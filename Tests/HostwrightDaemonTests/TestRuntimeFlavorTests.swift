import Foundation
import HostwrightRuntime
import XCTest

#if HOSTWRIGHT_TEST_RUNTIME
import CryptoKit
import HostwrightCLI
import HostwrightControlPlane
import HostwrightScheduler
import HostwrightCore
import HostwrightDaemonCore
@testable import HostwrightCluster
import HostwrightHealth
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
    func testFlaggedWorkerRelaysAnAuthorizedStandInThroughTheEnrolledLink() async throws {
        let home = try makeNodeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let endpoint = try LoopbackService()
        let project = UUID()
        let declared = RecordingServiceMap.Entry(projectUUID: project, service: "api", port: 8081, localPort: endpoint.port)
        let map = home.appendingPathComponent("stand-in-services.json")
        let arguments = try nodeArguments(home, iterations: 1) + [
            "--role", "worker", "--cluster-bind-interface", "lo0", "--cluster-bind-address", "127.0.0.1",
            "--cluster-bind-port", "8443", "--cluster-allow-peer", "127.0.0.1/32",
        ]
        let unapproved = try HostwrightTestRuntimeCommand.node(arguments: arguments)
        try JSONEncoder().encode([declared]).write(to: map)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: map.path)
        let node = try HostwrightTestRuntimeCommand.node(arguments: arguments)

        let store = SQLiteStateStore(configuration: node.configuration.stateStoreConfiguration)
        let controllerStore = SQLiteStateStore(path: home.appendingPathComponent("controller.sqlite").path)
        try store.migrate()
        try controllerStore.migrate()
        let link = try MeasuredWorkerLink(controlStore: controllerStore)
        let control = link.authority.controlNodeUUID
        let cluster = link.authority.clusterUUID
        let worker = link.workerID
        try store.withValidatedConnection {
            try $0.run("""
                INSERT INTO cluster_membership (singleton, cluster_uuid, node_uuid, control_node_uuid, ca_certificate_sha256,
                  certificate_generation, membership_epoch) VALUES (1, ?, ?, ?, ?, 1, 1)
                """, bindings: [cluster, worker, control].map { .text($0.uuidString.lowercased()) }
                    + [.text(link.authority.authoritySHA256)])
        }
        let authority = try ClusterWorkerAssignmentAuthority(clusterUUID: cluster, nodeUUID: worker, controlNodeUUID: control,
            caSHA256: link.authority.authoritySHA256, certificateGeneration: 1, membershipEpoch: 1,
            controlRelease: HostwrightIdentity.version, expiresAt: Date().addingTimeInterval(60))
        let resource = try await RecordedWorkerResetFixture.startService("api", project: project, runtime: node.runtime)
        let operation = try XCTUnwrap(UUID(uuidString: resource.operationID))
        let fence = try XCTUnwrap(UUID(uuidString: resource.fencingToken))
        let placed = ClusterReplicaPlacement(serviceName: "api", replicaIndex: 0, nodeUUID: worker, epoch: 1)
        let placement = try XCTUnwrap(UUID(uuidString: placed.placementID(projectUUID: project)))
        let placements = ClusterPlacementMap(projectUUID: project, replicas: [
            placed, .init(serviceName: "client", replicaIndex: 0, nodeUUID: control, epoch: 1),
        ])
        let manifest = try ManifestValidator.validated("""
            version: 3
            project: rehearsal
            services:
              api:
                image: registry.invalid/api@sha256:\(String(repeating: "a", count: 64))
                ports: [{target: \(declared.port), protocol: tcp}]
                resources: {requests: {cpus: 1, memory: 256MiB}, limits: {cpus: 1, memory: 256MiB}}
              client:
                image: registry.invalid/client@sha256:\(String(repeating: "a", count: 64))
                resources: {requests: {cpus: 1, memory: 256MiB}, limits: {cpus: 1, memory: 256MiB}}
            """)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let inputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: ManifestCanonicalEncoder.encode(manifest),
            canonicalPlacementMapJSON: String(decoding: encoder.encode(placements), as: UTF8.self))
        let scope = ClusterLifecyclePlanScope(nodeUUID: worker, assignmentGeneration: 1, placementMapSHA256: inputs.placementMapSHA256,
            fencingToken: fence, operationUUID: operation, remoteGates: [])
        let plan = try LifecyclePlan(command: .up, projectID: "project-rehearsal", projectName: "rehearsal",
            projectResourceUUID: project.uuidString.lowercased(), projectGeneration: 1, providerID: .appleContainerCLI,
            providerGeneration: 1, manifestSHA256: inputs.manifestSHA256, observationSHA256: String(repeating: "a", count: 64),
            capabilitySHA256: resource.capabilitySHA256, nodes: [], clusterScope: scope)
        let binding = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: project, generation: 1,
            fencingToken: fence, inputs: inputs).confirmed(nodePlanSHA256: plan.planSHA256)
        let now = ISO8601DateFormatter().string(from: Date())
        try store.withValidatedConnection {
            try $0.run("""
                INSERT INTO projects (id, name, manifest_hash, created_at, updated_at)
                VALUES ('project-rehearsal', 'rehearsal', ?, ?, ?)
                """, bindings: [.text(inputs.manifestSHA256), .text(now), .text(now)])
        }
        let journal = ClusterWorkerAssignmentJournal(store: store)
        let intent = try LifecycleSagaExecutor.acceptedWorkerIntent(plan)
        XCTAssertEqual(try journal.accept(binding, inputs: inputs, operationUUID: operation, authority: authority, intent: intent),
                       .accepted)
        _ = try store.operationGroups.resumeInterrupted(groupID: intent.id, expectedFencingToken: intent.fencingToken,
            lockOwner: "stand-in-fixture", lockExpiresAt: ISO8601DateFormatter().string(from: Date().addingTimeInterval(60)), updatedAt: now)
        try store.operationGroups.finish(groupID: intent.id, status: .succeeded, checkpoint: "verified",
            manualRecoveryHintRedacted: "", updatedAt: now, metadataJSONRedacted: "{}")
        let identity = RuntimeServiceIdentity(projectName: "rehearsal", serviceName: "api")
        try store.ownership.upsert(OwnershipRecord(id: "stand-in-api", resourceIdentifier: identity.managedResourceIdentifier,
            resourceType: "container", projectID: "project-rehearsal", serviceName: "api", runtimeAdapter: resource.providerID.rawValue,
            createdAt: now, observedAt: now, cleanupEligible: true, metadataJSONRedacted: "{}",
            identityVersion: RuntimeManagedResourceIdentity.currentVersion, resourceUUID: resource.resourceUUID,
            projectResourceUUID: resource.projectResourceUUID, fencingToken: resource.fencingToken,
            clusterPlacement: try ClusterOwnershipPlacement(nodeUUID: worker, placementID: placement, epoch: 1)))
        let target = try ClusterDependencyTarget(projectUUID: project, nodeUUID: worker, placementID: placement,
            placementEpoch: 1, assignmentGeneration: 1)
        let request = try ClusterWorkerServiceStreamRequest(sourceNodeUUID: control,
            target: .init(targetNodeUUID: worker, operationUUID: operation, binding: binding, targets: [target]),
            serviceName: "api", port: declared.port)
        let collector = ClusterAssignedReadinessCollection(store: store, runtime: node.environment.runtimeAdapterForProvider,
            allowRecordingInventory: true)
        let denied = ClusterAssignedReadinessCollection(store: store, runtime: unapproved.environment.runtimeAdapterForProvider,
            allowRecordingInventory: true)
        do {
            _ = try await DaemonClusterWorkerService.open(request, store: store, authority: authority, collector: denied,
                                                          requireLiveSession: {})
            XCTFail("A worker started without approval must refuse the loopback route.")
        } catch let error as ClusterEnrolledLinkError {
            XCTAssertEqual(error, .unauthorizedPeer)
        }
        let wrongSource = try ClusterWorkerServiceStreamRequest(sourceNodeUUID: UUID(), target: request.target,
            serviceName: "api", port: declared.port)
        do {
            _ = try await DaemonClusterWorkerService.open(wrongSource, store: store, authority: authority,
                collector: collector, requireLiveSession: {})
            XCTFail("Local approval must not override the source placement.")
        } catch ClusterAssignmentStateError.invalidAuthority {}
        let banner = Data([0xff, 0x00])
        let payload = Data([0x00, 0x4a, 0xff])
        let serving = Task { try await endpoint.serve(banner: banner, expected: payload) }
        defer { serving.cancel() }
        try await link.withSession(workerStore: store, serviceStream: { request, _, requireLive in
            return try await DaemonClusterWorkerService.open(request, store: store, authority: authority,
                collector: collector, requireLiveSession: requireLive)
        }) { session, timeout in
            let stream = try await session.openServiceStream(request, timeout: timeout, authorize: {})
            defer { stream.cancel() }
            let greeting = try await stream.receive(minimumBytes: banner.count, maximumBytes: banner.count)
            XCTAssertEqual(greeting, banner)
            try await stream.send(payload)
            try await stream.finishSending()
            let echoed = try await stream.receive(minimumBytes: payload.count, maximumBytes: payload.count)
            XCTAssertEqual(echoed, payload)
        }
        try await serving.value
    }

    func testRecordingWorkerReplaysAndRemovesInboundServiceNetwork() async throws {
        try await exerciseRecordingNetwork(remoteEndpoint: false)
    }

    func testRecordingWorkerRefusesOutboundDNSBeforeCreatingNetwork() async throws {
        try await exerciseRecordingNetwork(remoteEndpoint: true)
    }

    func testRecordingWorkerDoesNotReleasePortsForAnUnrelatedStoppedFence() async throws {
        try await exerciseRecordingNetwork(remoteEndpoint: false, replaceFence: true)
    }

    func testRecordingReadinessRequiresTheApprovedWorkloadAndARealReply() async throws {
        let server = try LoopbackService()
        let request = "GET /readyz HTTP/1.1\r\nHost: 127.0.0.1:\(server.port)\r\nConnection: close\r\n\r\n"
        let reply = "HTTP/1.1 200 OK\r\nContent-Length: 6\r\nConnection: close\r\n\r\nready\n"
        async let served: Void = server.serve(banner: Data(), expected: Data(request.utf8), reply: Data(reply.utf8))
        try await exerciseRecordingNetwork(remoteEndpoint: false, probePort: server.port)
        try await served
    }

    func testRecordingReadinessRejectsForeignProjectsAndAlteredExecBeforeMutation() async throws {
        try await exerciseRecordingNetwork(remoteEndpoint: false, probePort: 8080, foreign: true)
        try await exerciseRecordingNetwork(remoteEndpoint: false, probePort: 8080, altered: true)
    }

    func testRecordingReadinessRejectsRedirectsAmbiguousLengthsAndWrongBodies() {
        let message = "HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\nready\n"
        for replacement in ["302 Found", "503 Unavailable"] {
            XCTAssertFalse(DaemonClusterServiceSocket.isRecordingReady(Data(message.replacingOccurrences(
                of: "200 OK", with: replacement).utf8)))
        }
        for field in ["Content-Length: 7", "Content-Length: 6\r\nContent-Length: 6",
                      "Content-Length: 6\r\nTransfer-Encoding: chunked"] {
            XCTAssertFalse(DaemonClusterServiceSocket.isRecordingReady(Data(message.replacingOccurrences(
                of: "Content-Length: 6", with: field).utf8)))
        }
        XCTAssertFalse(DaemonClusterServiceSocket.isRecordingReady(Data((message + "extra").utf8)))
    }

    func testRecordingGatewayForwardsOnlyWhileTheControlPlacementIsReady() async throws {
        let port = try LoopbackService().port
        try await exerciseRecordingNetwork(remoteEndpoint: true, gatewayPort: port)
    }

    func testRecordingGatewayRelaysPinnedWorkerThroughControl() async throws {
        let port = try LoopbackService().port
        try await exerciseRecordingNetwork(remoteEndpoint: true, gatewayPort: port, relayWorker: UUID())
    }

    func testRecordingGatewayCannotRedirectControlApprovalToWorker() async throws {
        let port = try LoopbackService().port
        try await exerciseRecordingNetwork(remoteEndpoint: true, gatewayPort: port, relayWorker: UUID(), omitPin: true)
    }

    private struct CriticalDiskPressure: HostPressureProbe {
        func sample(at observationTime: Date) -> HostPressureSample {
            HostPressureSample(diskPressure: HostDiskPressureSnapshot(level: .critical), observedAt: observationTime)
        }
    }

    func testRecordingWorkerRefusesContainerStartUnderCriticalDiskPressure() async throws {
        try await exerciseRecordingNetwork(remoteEndpoint: false, criticalDisk: true)
    }

    private func exerciseRecordingNetwork(
        remoteEndpoint: Bool, replaceFence: Bool = false, probePort: UInt16? = nil,
        gatewayPort: UInt16? = nil, relayWorker: UUID? = nil, omitPin: Bool = false,
        foreign: Bool = false, altered: Bool = false, criticalDisk: Bool = false
    ) async throws {
        let home = try makeNodeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let project = UUID()
        var checks = ""
        if let port = probePort {
            let services = home.appendingPathComponent(RecordingServiceMap.filename)
            let entry = RecordingServiceMap.Entry(projectUUID: foreign ? UUID() : project, service: "web", port: 8080,
                                                  localPort: port)
            try JSONEncoder().encode([entry]).write(to: services)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: services.path)
            let suffix = altered ? "; print(1)" : ""
            checks = """

                entrypoint: ["python3", "-B", "/opt/hostwright-proof/cluster-proof-workload.py"]
                command: ["--bind", "0.0.0.0", "--port", "8080"]
                probes:
                  readiness:
                    exec: ["python3", "-B", "-c", "from urllib.request import urlopen; assert urlopen('http://127.0.0.1:8080/readyz', timeout=2).read() == b'ready\\\\n'\(suffix)"]
                    timeout: 7s
                    interval: 10s
            """
        }
        if let gatewayPort {
            let file = home.appendingPathComponent("stand-in-gateway.json")
            let route = RecordingServiceMap.Entry(projectUUID: project, service: relayWorker == nil ? "control-anchor" : "peer",
                                                  port: gatewayPort, destinationNodeUUID: omitPin ? nil : relayWorker)
            try JSONEncoder().encode([route]).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
        let node = try HostwrightTestRuntimeCommand.node(arguments: nodeArguments(home, iterations: 1) + [
            "--role", "worker", "--cluster-bind-interface", "lo0", "--cluster-bind-address", "127.0.0.1",
            "--cluster-bind-port", "8443", "--cluster-allow-peer", "127.0.0.1/32",
        ])
        let store = SQLiteStateStore(configuration: node.configuration.stateStoreConfiguration)
        try store.migrate()
        let enrolled: MeasuredWorkerLink?
        if gatewayPort != nil {
            let controlStore = SQLiteStateStore(path: home.appendingPathComponent("control.sqlite").path)
            try controlStore.migrate()
            enrolled = try MeasuredWorkerLink(controlStore: controlStore)
        } else {
            enrolled = nil
        }
        let worker = enrolled?.workerID ?? UUID()
        let control = enrolled?.authority.controlNodeUUID ?? UUID()
        let cluster = enrolled?.authority.clusterUUID ?? UUID()
        let epoch = enrolled?.authority.membershipEpoch ?? 1
        let generation = enrolled?.authority.authorityGeneration ?? 1
        let operation = UUID()
        let authoritySHA256 = enrolled?.authority.authoritySHA256 ?? String(repeating: "c", count: 64)
        try store.withValidatedConnection {
            try $0.run("""
                INSERT INTO cluster_membership (singleton, cluster_uuid, node_uuid, control_node_uuid, ca_certificate_sha256,
                    certificate_generation, membership_epoch) VALUES (1, ?, ?, ?, ?, ?, ?)
                """, bindings: [cluster, worker, control].map { .text($0.uuidString.lowercased()) } + [.text(authoritySHA256), .int64(generation), .int64(epoch)])
        }
        let authority = try ClusterWorkerAssignmentAuthority(clusterUUID: cluster, nodeUUID: worker, controlNodeUUID: control,
            caSHA256: authoritySHA256, certificateGeneration: generation, membershipEpoch: epoch, controlRelease: HostwrightIdentity.version,
            expiresAt: Date().addingTimeInterval(60))
        let image = "registry.invalid/web@sha256:" + String(repeating: "a", count: 64)
        let extraPort = remoteEndpoint ? "\n    ports: [{target: \(gatewayPort ?? 8081), protocol: tcp}]" : ""
        let remotePorts = relayWorker == nil ? extraPort : """

              peer:
                image: \(image)
                networks: [proof]
                resources: {requests: {cpus: 1, memory: 256MiB}, limits: {cpus: 1, memory: 256MiB}}\(extraPort)
            """
        let ingress = gatewayPort == nil ? """
            ingress:
              proof:
                port: 18080
                routes:
                  - {hostname: proof.example, targetService: web, targetPort: 8080}

            """ : ""
        let manifest = try ManifestCanonicalEncoder.encode(ManifestValidator.validated("""
            version: 3
            project: network-rehearsal
            networks: {proof: {}}
            \(ingress)services:
              control-anchor:
                image: \(image)
                networks: [proof]
                resources: {requests: {cpus: 1, memory: 256MiB}, limits: {cpus: 1, memory: 256MiB}}\(remotePorts)
              web:
                image: \(image)
                networks: [proof]
                ports: [{target: 8080, protocol: tcp}]\(checks)
                resources: {requests: {cpus: 1, memory: 256MiB}, limits: {cpus: 1, memory: 256MiB}}
            """))
        func metadata(_ id: UUID, _ name: String) throws -> ClusterPlacementMap.NodeMetadata {
            .init(try NodePlacementSnapshot(nodeID: id, capacity: ResourceVector(["cpu": 2]), allocation: .zero,
                architecture: "arm64", runtime: "linux-vm", provider: "apple-container-cli", labels: ["hostwright.io/node": name]))
        }
        var replicas: [ClusterReplicaPlacement] = [
            .init(serviceName: "control-anchor", replicaIndex: 0, nodeUUID: control, epoch: 1),
            .init(serviceName: "web", replicaIndex: 0, nodeUUID: worker, epoch: 1),
        ]
        var nodes = try [metadata(control, "control"), metadata(worker, "proof-worker")]
        if let relayWorker {
            replicas.append(.init(serviceName: "peer", replicaIndex: 0, nodeUUID: relayWorker, epoch: 1))
            nodes.append(try metadata(relayWorker, "peer-worker"))
        }
        let placements = ClusterPlacementMap(projectUUID: project, replicas: replicas, nodeMetadata: nodes)
        let initial = Dictionary(uniqueKeysWithValues: replicas.map { ($0.nodeUUID, Int64(1)) })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let inputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: manifest,
            canonicalPlacementMapJSON: String(decoding: encoder.encode(placements), as: UTF8.self))
        let offer = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: project, generation: 1,
            fencingToken: UUID(), inputs: inputs)
        let request = try ClusterWorkerPlanSliceRequest(targetNodeUUID: worker, operationUUID: operation, offer: offer,
                command: .up, timeoutSeconds: 20, parallelism: 1, assignmentGenerations: initial)
        let preview = LifecycleCLIOptions(command: .up, stateDatabasePath: store.path, dryRun: true,
                                          timeoutSeconds: request.timeoutSeconds, parallelism: request.parallelism)
        let plan = try ClusterWorkerLifecyclePlanning(environment: node.environment).preview(options: preview, offer: offer,
            operationUUID: operation, assignmentGenerations: request.assignmentGenerations, authority: authority)
        XCTAssertTrue(plan.nodes.contains { $0.action == .create })
        let subject = "mixed-recording-operator"
        let peer = CodeIdentity(teamIdentifier: "TESTTEAM01", signingIdentifier: "hostwright-mixed-recording",
            codeDirectoryHash: String(repeating: "a", count: 40), validationMode: .installedRequirement)
        let timestamp = ISO8601DateFormatter().string(from: Date())
        try store.controlIdentities.bootstrap(.init(subjectID: subject, userID: 501, codeIdentity: peer,
            declaredBySubjectID: subject, declaredAt: timestamp, updatedAt: timestamp))
        try store.rbac.bootstrapDefaultRolesAndOwner(subjectID: subject, timestamp: timestamp)
        let run = LifecycleCLIOptions(command: .up, stateDatabasePath: store.path, confirmationPlanSHA256: plan.planSHA256,
            dryRun: false, timeoutSeconds: request.timeoutSeconds, parallelism: request.parallelism)
        let probe: any HostPressureProbe = criticalDisk ? CriticalDiskPressure() : NominalWorkerPressure()
        let executor = DaemonWorkerLifecycleExecution(store: store, environment: node.environment, pressureProbe: probe)
        if foreign || altered {
            do {
                _ = try await executor.execute(request, confirmation: plan.planSHA256, options: run, authority: authority,
                    requireLiveSession: {})
                XCTFail("A foreign map or altered check must fail before provisioning.")
            } catch RuntimeProbeValidationError.capabilityUnavailable {
                let inventory = try await node.runtime.inventory()
                XCTAssertTrue(inventory.containers.isEmpty && inventory.networks.isEmpty)
            }
            return
        }
        if remoteEndpoint && (gatewayPort == nil || omitPin) {
            do {
                _ = try await executor.execute(request, confirmation: plan.planSHA256, options: run, authority: authority,
                    requireLiveSession: {})
                XCTFail("An unapproved remote destination must fail before provisioning.")
            } catch RuntimeAdapterError.mutationUnavailableByPolicy(let message) {
                XCTAssertTrue(message.contains("outbound DNS gateway"))
            }
            let untouched = try await node.runtime.inventory()
            XCTAssertTrue(untouched.networks.isEmpty)
            XCTAssertTrue(untouched.containers.isEmpty)
            XCTAssertTrue(try store.networks.listNetworks(projectUUID: project.uuidString.lowercased()).isEmpty)
            return
        }
        if criticalDisk {
            do {
                _ = try await executor.execute(request, confirmation: plan.planSHA256, options: run, authority: authority,
                    requireLiveSession: {})
                XCTFail("Critical disk pressure must block worker startup.")
            } catch RuntimeAdapterError.mutationUnavailableByPolicy(let message) {
                XCTAssertTrue(message.contains("disk-critical"), message)
            }
            let inventory = try await node.runtime.inventory()
            XCTAssertTrue(inventory.containers.isEmpty)
            return
        }
        let result = try await executor.execute(request, confirmation: plan.planSHA256, options: run, authority: authority,
            requireLiveSession: {})
        XCTAssertEqual(result.status, .succeeded)
        if let enrolled {
            let outbound = try XCTUnwrap(node.runtime.outbound)
            let placement = try XCTUnwrap(placements.replicas.first { $0.nodeUUID == (relayWorker ?? control) })
            try await verifyRecordingRelay(outbound, store: store, enrolled: enrolled,
                remote: placement, binding: offer.confirmed(nodePlanSHA256: plan.planSHA256), operation: operation)
        }
        let inventory = try await node.runtime.inventory()
        XCTAssertEqual(inventory.networks.count, 1)
        let network = try XCTUnwrap(inventory.networks.first)
        XCTAssertEqual(inventory.containers.count, 1)
        let container = try XCTUnwrap(inventory.containers.first)
        XCTAssertEqual(container.imageID, "sha256:" + String(repeating: "a", count: 64))
        let recorded = ["--node-home", home.path, "--inspect-recorded-placement"]
        let owner = try XCTUnwrap(container.ownership)
        let observation = await HostwrightTestRuntimeCommand.run(
            arguments: recorded + [owner.resourceUUID], shutdownToken: DaemonShutdownToken())
        XCTAssertEqual(observation.exitCode, 0, observation.standardError)
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(observation.standardOutput.utf8)) as? [String: Any])
        XCTAssertEqual(parsed["providerID"] as? String, "hostwright-test-recording-v1")
        XCTAssertEqual(parsed["inventorySHA256"] as? String, inventory.semanticSHA256)
        let row = try XCTUnwrap(parsed["container"] as? [String: Any])
        XCTAssertEqual(row["runtimeID"] as? String, container.runtimeID)
        XCTAssertEqual(row["imageID"] as? String, container.imageID)
        let missing = await HostwrightTestRuntimeCommand.run(
            arguments: recorded + [UUID().uuidString], shutdownToken: DaemonShutdownToken())
        XCTAssertEqual(missing.exitCode, 64)
        XCTAssertTrue(missing.standardOutput.isEmpty)
        XCTAssertEqual(container.networks.map(\.networkID), [network.runtimeID])
        XCTAssertEqual(network.ownership?.projectUUID, project.uuidString.lowercased())
        let replay = try await executor.execute(request, confirmation: plan.planSHA256, options: run, authority: authority,
            requireLiveSession: {})
        XCTAssertTrue([.succeeded, .alreadySucceeded].contains(replay.status))
        let reopened = HostwrightTestRecordingRuntime(homeDirectory: home, useLifecycleBinding: true)
        let persisted = try await reopened.inventory()
        XCTAssertEqual(persisted.networks, inventory.networks)
        XCTAssertEqual(persisted.containers, inventory.containers)

        func options(_ command: LifecycleCommandKind, _ confirmation: String? = nil) -> LifecycleCLIOptions {
            .init(command: command, stateDatabasePath: store.path, confirmationPlanSHA256: confirmation, dryRun: confirmation == nil,
                timeoutSeconds: request.timeoutSeconds, parallelism: request.parallelism)
        }
        let planner = ClusterWorkerLifecyclePlanning(environment: node.environment)
        let up = try offer.confirmed(nodePlanSHA256: plan.planSHA256)
        let schedule = try ClusterReplicaActionGraph(manifest: ManifestValidator.validated(manifest),
            placements: placements, controlNodeUUID: control).downReplicaSchedule().sha256()
        let down = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: project, generation: 2,
            fencingToken: UUID(), inputs: inputs)
        let downID = UUID()
        let generations: [UUID: Int64] = initial.mapValues { $0 + 1 }
        let stopPlan = try planner.previewDown(options: options(.down), offer: down, operationUUID: downID,
            assignmentGenerations: generations, predecessor: up, previousOperation: operation,
            scheduleSHA256: schedule, authority: authority)
        let stopRequest = try ClusterWorkerPlanSliceRequest(targetNodeUUID: worker, operationUUID: downID, offer: down,
            command: .down, timeoutSeconds: 20, parallelism: 1, assignmentGenerations: generations,
            down: .init(predecessor: up, previousOperationUUID: operation, scheduleSHA256: schedule, wave: 0))
        let stopped = try await executor.execute(stopRequest, confirmation: stopPlan.planSHA256,
            options: options(.down, stopPlan.planSHA256), authority: authority, requireLiveSession: {})
        XCTAssertEqual(stopped.status, .succeeded)
        let stoppedInventory = try await node.runtime.inventory()
        let target = ClusterWorkerResetRepository.Target(
            projectName: "network-rehearsal", serviceName: "web", instanceName: nil,
            resourceIdentifier: container.name, ownership: owner,
            placementID: try XCTUnwrap(placements.replicas.first { $0.nodeUUID == worker }).placementID(projectUUID: project),
            placementEpoch: 1)
        XCTAssertThrowsError(try ClusterWorkerReset.isRunning(target, in: stoppedInventory, mode: .isolatedRecording))
        XCTAssertThrowsError(try ClusterWorkerReset.isRunning(target, in: stoppedInventory, mode: .production,
                                                              confirmStopped: { _ in true }))
        XCTAssertFalse(try ClusterWorkerReset.isRunning(target, in: stoppedInventory, mode: .isolatedRecording,
            confirmStopped: { $0 == down.fencingToken.uuidString.lowercased() }))
        try store.withValidatedConnection(readOnly: true) { connection in
            let journal = ClusterWorkerAssignmentJournal(store: store)
            func verified(_ fence: UUID, owner expectedOwner: String? = nil, resource: String? = nil) throws -> Bool {
                try journal.verifiedRecordedStop(project: project, cluster: cluster, node: worker, ownerFence: expectedOwner ?? owner.fencingToken,
                    stoppedFence: fence.uuidString.lowercased(), resource: resource ?? container.name, on: connection)
            }
            XCTAssertTrue(try verified(down.fencingToken))
            XCTAssertFalse(try verified(UUID()))
            XCTAssertFalse(try verified(down.fencingToken, owner: UUID().uuidString.lowercased()))
            XCTAssertFalse(try verified(down.fencingToken, resource: "unrelated"))
        }
        let stoppedBinding = try down.confirmed(nodePlanSHA256: stopPlan.planSHA256)
        let removeID = UUID()
        let removal = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: project, generation: 3,
            fencingToken: UUID(), inputs: inputs)
        let next: [UUID: Int64] = initial.mapValues { $0 + 2 }
        if replaceFence {
            let path = home.appendingPathComponent(HostwrightTestRecordingRuntime.stateFile)
            let ledger = try String(contentsOf: path, encoding: .utf8)
            let changed = ledger.replacingOccurrences(of: down.fencingToken.uuidString.lowercased(),
                with: UUID().uuidString.lowercased())
            XCTAssertNotEqual(changed, ledger)
            try changed.write(to: path, atomically: true, encoding: .utf8)
        }
        let removePlan = try planner.previewRemoval(options: options(.rm), offer: removal, operationUUID: removeID,
            assignmentGenerations: next, down: stoppedBinding, downOperation: downID, authority: authority)
        let removeRequest = try ClusterWorkerPlanSliceRequest(targetNodeUUID: worker, operationUUID: removeID, offer: removal,
            command: .remove, timeoutSeconds: 20, parallelism: 1, assignmentGenerations: next,
            removal: .init(predecessor: stoppedBinding, previousOperationUUID: downID))
        let removed = try await executor.execute(removeRequest, confirmation: removePlan.planSHA256,
            options: options(.rm, removePlan.planSHA256), authority: authority, requireLiveSession: {})
        if replaceFence {
            XCTAssertEqual(removed.status, .safeHold)
            let retained = try await reopened.inventory()
            XCTAssertEqual(retained.networks, inventory.networks)
            XCTAssertEqual(retained.containers.first?.lifecycle, .stopped)
            XCTAssertFalse(try store.networkPorts.loadProject(projectUUID: project.uuidString.lowercased()).isEmpty)
            return
        }
        XCTAssertEqual(removed.status, .succeeded)
        let retry = try await executor.execute(removeRequest, confirmation: removePlan.planSHA256,
            options: options(.rm, removePlan.planSHA256), authority: authority, requireLiveSession: {})
        XCTAssertEqual(retry.status, .alreadySucceeded)
        let empty = try await reopened.inventory()
        XCTAssertTrue(empty.networks.isEmpty)
        XCTAssertTrue(empty.containers.isEmpty)
        XCTAssertTrue(try store.networks.listNetworks(projectUUID: project.uuidString.lowercased()).isEmpty)
    }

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

    func makeNodeHome() throws -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("hw-r-\(UUID().uuidString.prefix(10))", isDirectory: true)
        try FileManager.default.createDirectory(
            at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        return home
    }

    func nodeArguments(_ home: URL, iterations: Int) throws -> [String] {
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
