import Foundation
import HostwrightObservability
import HostwrightCluster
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
        try await exerciseExactReplicaRead(onControl: false, hasRelaySource: true)
    }

    func testControlReadsExactPersistedReplicaAndWithholdsLogsIfNativeIdentityChanges() async throws {
        try await exerciseExactReplicaRead(onControl: true, hasWorkerDependency: true)
    }

    func testControllerScaleDownReadsRetainedReplicaWithOriginalOwnershipFence() async throws {
        try await exerciseExactReplicaRead(onControl: true, controlScaleDown: true)
    }

    func testAppleCLIReadsNamedReplicaAndWithholdsLogsIfContainerTimestampsChange() async throws {
        try await exerciseExactReplicaRead(onControl: true, usesConfiguredName: true)
    }

    func testPassiveObservationDoesNotCertifyAConfiguredReadinessProbe() async throws {
        try await exerciseExactReplicaRead(onControl: true, usesConfiguredName: true, hasReadinessProbe: true)
    }

    func testWorkerDownReportsOnlyVerifiedStoppedSuccessorFence() async throws {
        try await exerciseExactReplicaRead(onControl: false, down: .production)
    }

    #if HOSTWRIGHT_TEST_RUNTIME
    func testRehearsalReadsRecordedReplicaAndActionsOnlyInRecordingMode() async throws {
        try await exerciseExactReplicaRead(onControl: false, recording: true)
    }

    func testRecordedWorkerDownReportsStoppedOnlyInRecordingMode() async throws {
        try await exerciseExactReplicaRead(onControl: false, down: .recording)
    }
    #endif

    private func requireServiceDenials(
        target: ClusterDependencyTarget, binding: ClusterAssignmentBinding, operation: UUID, relaySource: UUID,
        worker: ClusterWorkerAssignmentAuthority, reader: ClusterAssignedReadinessCollection, store: SQLiteStateStore,
        adapter: ReplicaReadAdapter
    ) async throws {
        let unknownProject = UUID()
        let foreignBinding = try ClusterAssignmentBinding(
            assignmentUUID: UUID(), projectUUID: unknownProject, generation: binding.generation,
            fencingToken: binding.fencingToken, manifestSHA256: binding.manifestSHA256,
            placementMapSHA256: binding.placementMapSHA256, nodePlanSHA256: binding.nodePlanSHA256)
        let foreignTarget = try ClusterDependencyTarget(
            projectUUID: unknownProject, nodeUUID: target.nodeUUID, placementID: target.placementID,
            placementEpoch: target.placementEpoch, assignmentGeneration: target.assignmentGeneration)
        let requests = [
            (target, binding, UUID(), "web", UInt16(8080)),
            (target, binding, relaySource, "db", UInt16(8080)),
            (target, binding, relaySource, "web", UInt16(8081)),
            (foreignTarget, foreignBinding, relaySource, "web", UInt16(8080)),
        ]
        let inventoryReads = adapter.inventoryReads.withLock { $0 }
        for (target, binding, source, service, port) in requests {
            let request = try ClusterWorkerServiceStreamRequest(
                sourceNodeUUID: source, target: .init(targetNodeUUID: target.nodeUUID, operationUUID: operation,
                    binding: binding, targets: [target]),
                serviceName: service, port: port)
            do {
                _ = try await DaemonClusterWorkerService.open(request, store: store, authority: worker,
                    collector: reader, requireLiveSession: {})
                XCTFail("A request outside the receiving assignment's L4 scope reached the endpoint.")
            } catch let error as ClusterAssignmentStateError {
                XCTAssertTrue(error == .invalidAuthority || error == .staleAssignment)
            }
        }
        XCTAssertEqual(adapter.inventoryReads.withLock { $0 }, inventoryReads)
        let reopened = SQLiteStateStore(configuration: store.configuration)
        let denials = try reopened.events.loadAll().filter { $0.type == ClusterEventKind.serviceStreamDenied.rawValue }
        let payloads = denials.compactMap(ClusterEventPayload.decode)
        XCTAssertEqual(payloads.count, requests.count)
        XCTAssertEqual(Set(payloads.map(\.nodeUUID)), [worker.nodeUUID])
        XCTAssertEqual(payloads.filter { $0.clusterOperationUUID == operation }.count, 3)
        for denial in denials {
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(denial.payloadJSONRedacted.utf8)) as? [String: String])
            XCTAssertEqual(Set(payload.keys), ["clusterOperationUUID", "nodeUUID"])
        }
    }

    private enum DownInventory { case production, recording }

    private func exerciseExactReplicaRead(onControl: Bool, usesConfiguredName: Bool = false, down: DownInventory? = nil,
                                         hasWorkerDependency: Bool = false, recording: Bool = false,
                                         hasReadinessProbe: Bool = false, hasRelaySource: Bool = false, controlScaleDown: Bool = false) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-inventory-replica-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        try store.migrate()
        let worker = try onControl ? nil : workerAuthority(store)
        let dependency = try hasWorkerDependency ? MeasuredWorkerLink(controlStore: store) : nil
        let control: ClusterWorkerRemovalAuthority?
        if let dependency {
            control = dependency.authority
            let workerStore = SQLiteStateStore(path: root.appendingPathComponent("dependency.sqlite").path)
            try workerStore.migrate()
            _ = try await dependency.ingestMeasurement(from: workerStore, into: ClusterNodeRepository(store: store))
        } else if onControl {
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
        let baseManifest = """
            version: 3
            project: replica
            services:
              web:
                image: local/web:latest
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
            """
        let relaySource = hasRelaySource ? UUID() : nil
        let relayConfiguration = hasRelaySource ? "\n    replicas: 2\n    ports: [{target: 8080, protocol: tcp}]"
            : dependency != nil ? "\n    ports: [{target: 8080, protocol: tcp}]" : ""
        let dependencyManifest = """

                dependsOn: {db: ready}
              db:
                image: local/db:latest
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
            """
        let probeManifest = """
                probes:
                  readiness:
                    exec: ["/bin/check-ready"]
            """
        let scaleConfiguration = controlScaleDown ? "\n    replicas: 2" : ""
        let manifest = try ManifestValidator.validated(baseManifest + scaleConfiguration + relayConfiguration + (hasReadinessProbe ? "\n" + probeManifest : "")
            + (dependency == nil ? "" : "\n" + dependencyManifest))
        let placement = ClusterReplicaPlacement(serviceName: "web", replicaIndex: 0, nodeUUID: nodeID, epoch: 1)
        let placementID = try XCTUnwrap(UUID(uuidString: placement.placementID(projectUUID: project)))
        let dependencyPlacement = dependency.map { ClusterReplicaPlacement(serviceName: "db", replicaIndex: 0, nodeUUID: $0.workerID, epoch: 1) }
        let relayPlacement = relaySource.map { ClusterReplicaPlacement(serviceName: "web", replicaIndex: 1, nodeUUID: $0, epoch: 1) }
        let retiring = controlScaleDown ? ClusterReplicaPlacement(serviceName: "web", replicaIndex: 1, nodeUUID: nodeID, epoch: 1) : nil
        let map = ClusterPlacementMap(projectUUID: project, replicas: [placement] + [dependencyPlacement, relayPlacement, retiring].compactMap { $0 })
        let graph = try ClusterReplicaActionGraph(manifest: manifest, placements: map, controlNodeUUID: control?.controlNodeUUID ?? nodeID)
        let generations = Dictionary(uniqueKeysWithValues: Set(map.replicas.map(\.nodeUUID)).map { ($0, Int64(1)) })
        let gates = try graph.lifecycleGates(for: nodeID, projectUUID: project, generations: generations, direction: .start)
        if dependency != nil { XCTAssertEqual(gates.count, 1) }
        let inputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: ManifestCanonicalEncoder.encode(manifest),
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
                                fencingToken: fence, operationUUID: operation, remoteGates: gates)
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
            let roster = ClusterNodeRepository(store: store)
            var assignments = [nodeID: binding]
            if let dependency {
                let offer = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: project, generation: 1,
                                                       fencingToken: UUID(), inputs: inputs)
                assignments[dependency.workerID] = try offer.confirmed(nodePlanSHA256: String(repeating: "c", count: 64))
            }
            let pins = try Dictionary(uniqueKeysWithValues: assignments.keys.map { node in
                let row = try XCTUnwrap(roster.load(nameOrUUID: node.uuidString))
                return (node, ClusterNodeRepository.PlacementPin(name: row.name,
                    metadataDigest: try XCTUnwrap(row.placementMetadataDigest()), report: try XCTUnwrap(row.capacity)))
            })
            let nodePlans = try assignments.map { node, binding in
                try ClusterNodePlanReference(nodeUUID: node, assignmentGeneration: binding.generation, nodePlanSHA256: binding.nodePlanSHA256)
            }
            let commitment = try ClusterPlanCommitment(nodePlans: nodePlans, crossNodeDependencyEdges: Array(graph.dependencies))
            let path = root.appendingPathComponent("hostwright.yaml").path
            _ = try journal.begin(operation: operation, project: project, planSHA256: commitment.clusterPlanSHA256, inputs: inputs,
                options: .init(authority: control, subject: "operator", timeoutSeconds: 30, parallelism: 1, controlManifestPath: path),
                assignments: assignments, placementPins: pins, authority: control)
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
            if let dependency {
                try journal.record(operation: operation, project: project, node: dependency.workerID, outcome: .init(status: .executed), authority: control)
            }
            try journal.record(operation: operation, project: project, node: nodeID, outcome: .init(status: .executed), authority: control)
        }

        let evidence = RuntimeInventoryOwnershipEvidence(
            resourceUUID: resource.uuidString.lowercased(), projectUUID: project.uuidString.lowercased(),
            resourceGeneration: 1, projectGeneration: 1, providerID: .appleContainerCLI, providerGeneration: 1,
            fencingToken: fence.uuidString.lowercased()
        )
        if let down, let worker {
            try await exerciseDown(store: store, authority: worker, previous: binding, previousPlan: plan, inputs: inputs,
                                   identity: identity, evidence: evidence, kind: down)
            return
        }
        let target = try ClusterDependencyTarget(projectUUID: project, nodeUUID: nodeID,
            placementID: placementID, placementEpoch: 1, assignmentGeneration: binding.generation)

        #if HOSTWRIGHT_TEST_RUNTIME
        if recording, let worker {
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
                _ = try await productionReader.observeReplicas([target], binding: binding, operationUUID: operation, authority: worker)
                XCTFail("Production inspection must reject recording inventory.")
            } catch RuntimeInventoryError.invalidAuthority {}

            let reader = ClusterAssignedReadinessCollection(store: store, runtime: { _ in runtime }, allowRecordingInventory: true)
            let samples = try await reader.observeReplicas([target], binding: binding, operationUUID: operation, authority: worker)
            XCTAssertEqual(samples.first?.observation?.lifecycle, .running)
            XCTAssertEqual(samples.first?.observation?.readiness, .runningWithoutHealthChecks)
            XCTAssertNotNil(samples.first?.observation?.runtimeInstanceUUID)
            let tail = try await reader.replicaLogs(target, binding: binding, operationUUID: operation, lineLimit: 1,
                                                    authority: worker, authorize: {})
            XCTAssertEqual(tail, .tail(try ClusterReplicaLogTail(lineLimit: 1, raw: "Recorded start web")))

            let reopened = HostwrightTestRecordingRuntime(homeDirectory: root, useLifecycleBinding: true)
            let persisted = try await reopened.inventory()
            XCTAssertEqual(persisted.authority, .testRecordingRuntimeLedger)
            XCTAssertEqual(persisted.containers.first?.runtimeID, samples.first?.observation?.runtimeInstanceUUID?.uuidString.lowercased())
            return
        }
        #endif

        let originalInstance = UUID()
        let created = "2026-07-26T23:10:00Z"
        let originalLifetime = try XCTUnwrap(RuntimeContainerTimestamps(createdAt: created))
        let replacementLifetime = try XCTUnwrap(RuntimeContainerTimestamps(createdAt: "2026-07-26T23:10:00.123456Z"))
        let health: RuntimeInventoryHealth = usesConfiguredName ? .init(availability: .unsupported) : .init(availability: .available, state: .healthy)
        let recorded = try inventory(identifier: identifier, runtimeID: usesConfiguredName ? identifier : originalInstance.uuidString.lowercased(),
            identity: identity, evidence: evidence, timestamps: usesConfiguredName ? originalLifetime : nil, health: health)
        let replacement = try inventory(identifier: identifier, runtimeID: usesConfiguredName ? identifier : UUID().uuidString.lowercased(),
            identity: identity, evidence: evidence, timestamps: usesConfiguredName ? replacementLifetime : nil)
        let adapter = ReplicaReadAdapter(snapshot: recorded, replacement: replacement) {
            try store.withValidatedConnection { connection in
                try connection.run("UPDATE ownership_records SET fencing_token = ? WHERE resource_uuid = ?",
                    bindings: [.text(UUID().uuidString.lowercased()), .text(resource.uuidString.lowercased())])
            }
        }
        let reader = ClusterAssignedReadinessCollection(store: store, runtime: { _ in adapter })

        if controlScaleDown {
            let retained = try ClusterAssignmentRecoveryInputs(canonicalManifest: ManifestCanonicalEncoder.encode(ManifestValidator.validated(baseManifest)),
                canonicalPlacementMapJSON: String(decoding: ControlPlaneCanonicalJSON.encode(ClusterPlacementMap(projectUUID: project,
                    replicas: [placement])), as: UTF8.self))
            try await exerciseControlScaleDown(store: store, authority: XCTUnwrap(control), original: plan, retained: retained,
                target: target, instance: originalInstance, resource: resource, reader: reader)
            return
        }
        let controlStatus = try control.flatMap { try journal.projectStatus(project: project, authority: $0) }
        let samples: [ClusterReplicaObservation]
        if let worker {
            samples = try await reader.observeReplicas([target], binding: binding, operationUUID: operation, authority: worker)
            if let relaySource {
                let endpoint = try await reader.serviceEndpoint(target, binding: binding, operationUUID: operation,
                    sourceNodeUUID: relaySource, serviceName: "web", port: 8080, authority: worker)
                XCTAssertEqual(endpoint.owner.resourceUUID, resource.uuidString.lowercased())
                try await requireServiceDenials(target: target, binding: binding, operation: operation, relaySource: relaySource,
                                                worker: worker, reader: reader, store: store, adapter: adapter)
            }
        } else {
            samples = try await reader.observeControlReplicas([target], expected: XCTUnwrap(controlStatus),
                                                             authority: XCTUnwrap(control), authorize: {})
            if let dependency, let control, let controlStatus {
                func endpoint(source: UUID = dependency.workerID, port: UInt16 = 8080) async throws
                    -> ClusterAssignedReadinessCollection.VerifiedServiceEndpoint {
                    try await reader.controlServiceEndpoint(target, expected: controlStatus, sourceNodeUUID: source,
                        serviceName: "web", port: port, authority: control, authorize: {})
                }
                let exact = try await endpoint()
                XCTAssertEqual(exact.owner.resourceUUID, resource.uuidString.lowercased())
                for (source, port) in [(UUID(), UInt16(8080)), (dependency.workerID, UInt16(8081))] {
                    do {
                        _ = try await endpoint(source: source, port: port)
                        XCTFail("Control exposed an endpoint outside the confirmed TCP service scope.")
                    } catch let error as ClusterAssignmentStateError {
                        XCTAssertEqual(error, .invalidAuthority)
                    }
                }
                adapter.readsUntilReplacement.withLock { $0 = 2 }
                do {
                    _ = try await endpoint()
                    XCTFail("Control exposed an endpoint after its native instance changed.")
                } catch let error as ClusterAssignmentStateError {
                    XCTAssertEqual(error, .staleAssignment)
                }
                adapter.inventoryChanged.withLock { $0 = false }
                let sourceStore = SQLiteStateStore(path: root.appendingPathComponent("source-relay.sqlite").path)
                try sourceStore.migrate()
                let links = DaemonClusterControlLinks()
                let transport = Mutex<ClusterQUICLink?>(nil)
                let ready = Mutex<ClusterGatewayReadinessUpdate?>(nil)
                let audit = TamperEvidentAuditTrail(store: store, keyStore: InMemoryAuditSigningKeyStore())
                let relay = DaemonClusterServiceRelay(store: store, links: links, auditRecorder: audit, controlRuntime: { _ in adapter })
                try await dependency.withTransport(workerStore: sourceStore, gatewayReadiness: { update, _, _, authorize in
                    try authorize()
                    ready.withLock { $0 = update }
                }, registerWorkerRelay: { link, _, authorize in
                    try authorize()
                    transport.withLock { $0 = link }
                    return { transport.withLock { $0 = nil } }
                }) { session, timeout, _, _ in
                    let link = DaemonClusterControlLinks.Link(target: .init(nodeUUID: dependency.workerID, address: "127.0.0.1:4431",
                        serverSHA256: session.worker.certificateSHA256), authority: control, session: session)
                    try links.register(link, repository: ClusterWorkerRemovalRepository(store: store))
                    defer { links.discard(link) }
                    session.receiveServiceRelays { try await relay.serve($0, from: link) }
                    let publisher = DaemonClusterGatewayReadiness(store: store, links: links, controlRuntime: { _ in adapter })
                    try await publisher.publish(project: project, authority: control, sequence: 1)
                    let sourceBinding = try XCTUnwrap(controlStatus.nodes[dependency.workerID]?.binding)
                    let update = try XCTUnwrap(ready.withLock { $0 })
                    XCTAssertEqual(update.binding, sourceBinding)
                    XCTAssertEqual(update.placements, [placementID])
                    let raw = try XCTUnwrap(transport.withLock { $0 })
                    let request = ClusterServiceRelayWire.Request(requestUUID: UUID(), projectUUID: project, operationUUID: operation,
                        sourceAssignmentUUID: sourceBinding.assignmentUUID, destinationNodeUUID: nodeID,
                        placementID: placementID, service: "web", port: 8080, release: HostwrightIdentity.version)
                    let reads = adapter.inventoryReads.withLock { $0 }
                    do {
                        let stream = try await withQUICTimeout(timeout) {
                            try await DaemonClusterServiceRelay.open(request, on: raw, authorize: {}).stream
                        }
                        stream.cancel()
                        XCTFail("A control endpoint without an owned network received an open receipt.")
                    } catch {
                        XCTAssertNotEqual(error as? ClusterQUICLinkError, .timedOut)
                    }
                    XCTAssertGreaterThan(adapter.inventoryReads.withLock { $0 }, reads)
                    let export = try audit.exportVerified()
                    XCTAssertEqual(try TamperEvidentAuditTrail.verifyExport(export).health, .healthy)
                    let relayRecords = try JSONDecoder().decode(AuditExportBundle.self, from: export).records
                        .map(\.record).filter { $0.reasonCode.hasPrefix("cluster.relay.service-open.") }
                    XCTAssertEqual(relayRecords.map(\.outcome), ["accepted", "unconfirmed"])
                    XCTAssertEqual(Set(relayRecords.compactMap(\.requestID)), [request.requestUUID.uuidString.lowercased()])
                    XCTAssertEqual(Set(relayRecords.compactMap(\.operationRef)), [operation.uuidString.lowercased()])
                    let denials = try store.events.loadAll().filter { $0.type == ClusterEventKind.serviceStreamDenied.rawValue }
                    XCTAssertEqual(denials.count, 1)
                    let denial = try XCTUnwrap(denials.first)
                    XCTAssertEqual(denial.severity, .warning)
                    let projection = try XCTUnwrap(ClusterEventPayload.decode(denial))
                    XCTAssertEqual(projection.nodeUUID, control.controlNodeUUID)
                    XCTAssertEqual(projection.clusterOperationUUID, operation)
                }
            }
        }
        let observed = try XCTUnwrap(samples.first?.observation)
        XCTAssertEqual(observed.lifecycle, .running)
        XCTAssertEqual(observed.health, health)
        XCTAssertEqual(observed.readiness, hasReadinessProbe ? nil : usesConfiguredName ? .runningWithoutHealthChecks : .nativeHealth)
        XCTAssertEqual(observed.resourceUUID, resource)
        XCTAssertEqual(observed.runtimeInstanceUUID, usesConfiguredName ? nil : originalInstance)
        if hasReadinessProbe {
            let probing = ClusterAssignedReadinessCollection(store: store, runtime: { _ in adapter }, probe: { _ in
                adapter.inventoryChanged.withLock { $0 = true }
                return true
            })
            let facts = try await probing.collectControlUp([target], binding: binding, operation: operation,
                authority: XCTUnwrap(control), authorize: {})
            XCTAssertEqual(facts.map(\.state), [.unavailable])
            XCTAssertTrue(adapter.inventoryChanged.withLock { $0 }, "The instance changed during a successful probe")
            adapter.inventoryChanged.withLock { $0 = false }
        }
        func log() async throws -> ClusterReplicaLogRead {
            if let worker {
                return try await reader.replicaLogs(target, binding: binding, operationUUID: operation, lineLimit: 1,
                                                    authority: worker, authorize: {})
            }
            return try await reader.controlReplicaLogs(target, expected: XCTUnwrap(controlStatus), lineLimit: 1,
                                                       authority: XCTUnwrap(control), authorize: {})
        }
        let tail = try await log()
        XCTAssertEqual(tail, .tail(try ClusterReplicaLogTail(lineLimit: 1, raw: "token=fixture-native-secret\n")))

        if let worker {
            let initialInventoryReads = adapter.inventoryReads.withLock { $0 }
            let initialLogReads = adapter.logReads.withLock { $0 }
            let query = ClusterWorkerReplicaLogsQuery(target: .init(targetNodeUUID: target.nodeUUID,
                operationUUID: operation, binding: binding, targets: [target]), lineLimit: 1)
            let audit = TamperEvidentAuditTrail(store: store, keyStore: InMemoryAuditSigningKeyStore())
            do {
                _ = try await DaemonClusterReplicaLogs.workerRead(query, authority: worker, collector: reader, audit: audit) {
                    guard adapter.inventoryReads.withLock({ $0 }) == initialInventoryReads else {
                        throw ClusterEnrolledLinkError.unauthorizedPeer
                    }
                }
                XCTFail("Retired authorization must refuse the log read.")
            } catch let error as ClusterEnrolledLinkError {
                XCTAssertEqual(error, .unauthorizedPeer)
            }
            XCTAssertEqual(adapter.logReads.withLock { $0 }, initialLogReads)

            let exec = ClusterWorkerReplicaExecQuery(target: query.target, arguments: ["/bin/echo", "audit fixture"])
            let cancelledAudit = ClusterReadAuditHook(trail: audit) { event in
                if event.reasonCode == "cluster.exec.accepted" { withUnsafeCurrentTask { $0?.cancel() } }
            }
            let cancelledExec = Task {
                try await DaemonClusterReplicaExec.workerExecute(exec, authority: worker, collector: reader, store: store,
                    audit: cancelledAudit, commandRunner: { _, _, _ in
                        XCTFail("A cancelled command reached the runtime.")
                        throw CancellationError()
                    }, authorize: {})
            }
            do {
                _ = try await cancelledExec.value
                XCTFail("A cancelled replica command returned a result.")
            } catch {
                XCTAssertTrue(error is CancellationError)
            }
            let export = try audit.exportVerified()
            XCTAssertEqual(try TamperEvidentAuditTrail.verifyExport(export).health, .healthy)
            let attempts = try JSONDecoder().decode(AuditExportBundle.self, from: export).records.map(\.record)
                .filter { $0.reasonCode.hasPrefix("cluster.exec.") }
            XCTAssertEqual(attempts.map(\.outcome), ["accepted", "failed"])
            XCTAssertEqual(Set(attempts.compactMap(\.requestID)), [exec.target.requestUUID.uuidString.lowercased()])
            XCTAssertEqual(Set(attempts.compactMap(\.operationRef)), [operation.uuidString.lowercased()])
        }

        if usesConfiguredName && !hasReadinessProbe {
            let readsBeforeReplacement = adapter.logReads.withLock { $0 }
            adapter.readsUntilReplacement.withLock { $0 = 2 }
            do {
                _ = try await log()
                XCTFail("A named instance replaced before the log read must be refused.")
            } catch let error as ClusterAssignmentStateError {
                XCTAssertEqual(error, .staleAssignment)
            }
            XCTAssertEqual(adapter.logReads.withLock { $0 }, readsBeforeReplacement)
            adapter.inventoryChanged.withLock { $0 = false }
        }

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

    private func exerciseControlScaleDown(
        store: SQLiteStateStore, authority: ClusterWorkerRemovalAuthority, original: LifecyclePlan,
        retained: ClusterAssignmentRecoveryInputs, target: ClusterDependencyTarget, instance: UUID, resource: UUID,
        reader: ClusterAssignedReadinessCollection
    ) async throws {
        let journal = ClusterInitialUpJournal(store: store)
        let node = authority.controlNodeUUID
        let startingStatus = try XCTUnwrap(journal.projectStatus(project: target.projectUUID, authority: authority))
        let previous = try XCTUnwrap(journal.load(project: target.projectUUID))
        let source = try XCTUnwrap(previous.assignments[node])
        let path = try XCTUnwrap(previous.options.controlManifestPath)
        let operation = UUID()
        let offer = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: target.projectUUID, generation: 2,
            fencingToken: UUID(), inputs: retained)
        let originalNode = try XCTUnwrap(original.nodes.first)
        let identifier = try XCTUnwrap(originalNode.resourceIdentifier)
        let verify = try LifecyclePlanNode(key: "verify-retained-web", action: .verify, serviceName: "web",
            resourceIdentifier: identifier, resourceUUID: originalNode.resourceUUID, resourceGeneration: originalNode.resourceGeneration,
            fencingToken: offer.fencingToken.uuidString.lowercased(),
            preconditions: [.init(kind: "runtime-instance", subject: identifier, expectedValue: instance.uuidString.lowercased()),
                .init(kind: "source-fence", subject: identifier, expectedValue: source.fencingToken.uuidString.lowercased())],
            clusterPlacement: originalNode.clusterPlacement)
        let stop = try LifecyclePlan(command: .stop, projectID: original.projectID, projectName: original.projectName,
            projectResourceUUID: original.projectResourceUUID, projectGeneration: original.projectGeneration, providerID: original.providerID,
            providerGeneration: original.providerGeneration, manifestSHA256: retained.manifestSHA256,
            observationSHA256: original.observationSHA256, capabilitySHA256: original.capabilitySHA256, nodes: [verify],
            clusterScope: .init(nodeUUID: node, assignmentGeneration: offer.generation, placementMapSHA256: retained.placementMapSHA256,
                fencingToken: offer.fencingToken, operationUUID: operation, remoteGates: [],
                supersededStop: .init(assignmentUUID: offer.assignmentUUID, predecessor: source.assignmentUUID,
                    predecessorOperation: previous.operationUUID, predecessorFence: source.fencingToken, retiresLocalPlacements: true)))
        let intent = try LifecycleSagaExecutor.acceptedWorkerIntent(stop)
        let binding = try offer.confirmed(nodePlanSHA256: stop.planSHA256)
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let code = CodeIdentity(teamIdentifier: "TESTTEAM01", signingIdentifier: "hostwright-scale-down-observation",
            codeDirectoryHash: String(repeating: "a", count: 40), validationMode: .installedRequirement)
        try store.controlIdentities.bootstrap(.init(subjectID: "operator", userID: 501, codeIdentity: code,
            declaredBySubjectID: "operator", declaredAt: timestamp, updatedAt: timestamp))
        let options = ClusterInitialUpJournal.Options(authority: authority, subject: "operator", timeoutSeconds: 30,
            parallelism: 1, controlManifestPath: path, sourceManifestPath: path)
        let confirmation = String(repeating: "f", count: 64)
        _ = try journal.reserveScaleDown(operation: operation, previous: previous, planSHA256: confirmation, inputs: retained,
            options: options, assignments: [node: binding], authority: authority, operatorGeneration: 1)
        try journal.stageControlScaleDownIntent(intent, binding: binding, operation: operation, confirmation: confirmation,
            predecessor: source, manifestPath: path, authority: authority)
        _ = try store.operationGroups.resumeInterrupted(groupID: intent.id, expectedFencingToken: intent.fencingToken,
            lockOwner: "replica-reader-fixture", lockExpiresAt: ISO8601DateFormatter().string(from: Date().addingTimeInterval(60)),
            updatedAt: timestamp)
        try store.operationGroups.finish(groupID: intent.id, status: .succeeded, checkpoint: "verified",
            manualRecoveryHintRedacted: "", updatedAt: timestamp, metadataJSONRedacted: "{}")
        _ = try journal.recordScaleDownReceipt(project: target.projectUUID, confirmation: confirmation, operation: operation,
            node: node, binding: binding, leaf: nil, authority: authority)
        let expected = try XCTUnwrap(journal.projectStatus(project: target.projectUUID, authority: authority))
        let retainedTarget = try ClusterDependencyTarget(projectUUID: target.projectUUID, nodeUUID: node,
            placementID: target.placementID, placementEpoch: target.placementEpoch, assignmentGeneration: binding.generation)
        let samples = try await reader.observeControlReplicas([retainedTarget], expected: expected, authority: authority, authorize: {})
        XCTAssertEqual(samples.first?.observation?.runtimeInstanceUUID, instance)
        XCTAssertEqual(samples.first?.observation?.resourceUUID, resource)
        let facts = try await reader.collectControlUp([retainedTarget], binding: binding, operation: operation,
            authority: authority, authorize: {})
        XCTAssertEqual(facts.map(\.state), [.ready])
        do {
            _ = try await reader.observeControlReplicas([target], expected: startingStatus, authority: authority, authorize: {})
            XCTFail("The pre-scale-down status must not authorize current replica observations.")
        } catch ClusterAssignmentStateError.staleAssignment {}
        try store.withValidatedConnection {
            try $0.run("UPDATE ownership_records SET fencing_token = ? WHERE resource_uuid = ?",
                bindings: [.text(binding.fencingToken.uuidString.lowercased()), .text(resource.uuidString.lowercased())])
        }
        let refenced = try await reader.collectControlUp([retainedTarget], binding: binding, operation: operation,
            authority: authority, authorize: {})
        XCTAssertEqual(refenced.map(\.state), [.unavailable])
    }

    private func exerciseDown(
        store: SQLiteStateStore, authority: ClusterWorkerAssignmentAuthority, previous: ClusterAssignmentBinding,
        previousPlan: LifecyclePlan, inputs: ClusterAssignmentRecoveryInputs, identity: RuntimeServiceIdentity,
        evidence: RuntimeInventoryOwnershipEvidence, kind: DownInventory
    ) async throws {
        let placement = try XCTUnwrap(previousPlan.nodes.first?.clusterPlacement)
        let prior = try XCTUnwrap(previousPlan.clusterScope)
        let operation = UUID()
        let fence = UUID()
        let offer = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: previous.projectUUID, generation: 2,
                                               fencingToken: fence, inputs: inputs)
        let schedule = try ClusterDownReplicaSchedule(projectUUID: previous.projectUUID, waves: [[placement]])
        let stop = try LifecyclePlanNode(key: "stop-web", action: .stop, serviceName: identity.serviceName,
            resourceIdentifier: identity.managedResourceIdentifier, resourceUUID: evidence.resourceUUID, resourceGeneration: 1,
            fencingToken: fence.uuidString.lowercased(), clusterPlacement: placement)
        let scope = ClusterLifecyclePlanScope(nodeUUID: authority.nodeUUID, assignmentGeneration: offer.generation,
            placementMapSHA256: inputs.placementMapSHA256, fencingToken: fence, operationUUID: operation, remoteGates: [],
            down: .init(assignmentUUID: offer.assignmentUUID, previousAssignmentUUID: previous.assignmentUUID,
                        previousOperationUUID: prior.operationUUID, scheduleSHA256: try schedule.sha256()))
        let plan = try LifecyclePlan(command: .down, projectID: previousPlan.projectID, projectName: previousPlan.projectName,
            projectResourceUUID: previousPlan.projectResourceUUID, projectGeneration: 1, providerID: .appleContainerCLI, providerGeneration: 1,
            manifestSHA256: inputs.manifestSHA256, observationSHA256: previousPlan.observationSHA256,
            capabilitySHA256: previousPlan.capabilitySHA256, nodes: [stop], clusterScope: scope)
        let binding = try offer.confirmed(nodePlanSHA256: plan.planSHA256)
        let intent = try LifecycleSagaExecutor.acceptedWorkerIntent(plan)
        _ = try ClusterWorkerAssignmentJournal(store: store).acceptDown(binding, replacing: previous, previousOperation: prior.operationUUID,
            inputs: inputs, operationUUID: operation, authority: authority, intent: intent, requireLiveSession: {})
        let target = try ClusterDependencyTarget(projectUUID: binding.projectUUID, nodeUUID: authority.nodeUUID,
            placementID: placement.placementID, placementEpoch: placement.epoch, assignmentGeneration: binding.generation)
        func stoppedInventory(fence: UUID) throws -> RuntimeInventory {
            let stopped = RuntimeInventoryOwnershipEvidence(resourceUUID: evidence.resourceUUID, projectUUID: evidence.projectUUID,
                resourceGeneration: 1, projectGeneration: 1, providerID: .appleContainerCLI, providerGeneration: 1,
                fencingToken: fence.uuidString.lowercased())
            let snapshot = try inventory(identifier: identity.managedResourceIdentifier, runtimeID: UUID().uuidString.lowercased(),
                identity: identity, evidence: stopped, lifecycle: .stopped)
            #if HOSTWRIGHT_TEST_RUNTIME
            if kind == .recording {
                return try RuntimeInventoryBuilder.buildRecordingLedger(machine: snapshot.machine, containers: snapshot.containers)
            }
            #endif
            return snapshot
        }
        let stopped: RuntimeInventory
        #if HOSTWRIGHT_TEST_RUNTIME
        if kind == .recording {
            stopped = try await recordStoppedContainer(store: store, identity: identity, evidence: evidence,
                previousOperation: prior.operationUUID, stopOperation: operation, successorFence: fence)
        } else {
            stopped = try stoppedInventory(fence: fence)
        }
        #else
        stopped = try stoppedInventory(fence: fence)
        #endif
        let unrelatedFence = try stoppedInventory(fence: UUID())
        let adapter = ReplicaReadAdapter(snapshot: stopped, replacement: unrelatedFence) {}
        func collect(allowRecording: Bool) async throws -> [ClusterDependencyFact] {
            let reader = ClusterAssignedReadinessCollection(store: store, runtime: { _ in adapter }, allowRecordingInventory: allowRecording)
            return try await reader.collect([target], binding: binding, operationUUID: operation, authority: authority)
        }
        if kind == .recording {
            do {
                _ = try await collect(allowRecording: false)
                XCTFail("Production must refuse recording inventory.")
            } catch RuntimeInventoryError.invalidAuthority {}
        }
        let unverified = try await collect(allowRecording: kind == .recording)
        XCTAssertEqual(unverified.first?.state, .unavailable)
        let timestamp = ISO8601DateFormatter().string(from: Date())
        _ = try store.operationGroups.resumeInterrupted(groupID: intent.id, expectedFencingToken: intent.fencingToken,
            lockOwner: "replica-reader-fixture", lockExpiresAt: ISO8601DateFormatter().string(from: Date().addingTimeInterval(60)), updatedAt: timestamp)
        try store.operationGroupSteps.append(.init(id: UUID().uuidString.lowercased(), groupID: intent.id, stepKey: stop.key, direction: .forward,
            plannedActionType: stop.action.rawValue, serviceName: stop.serviceName, resourceIdentifier: stop.resourceIdentifier,
            stepIdempotencyKey: stop.idempotencyKey, status: .succeeded, startedAt: timestamp, updatedAt: timestamp, finishedAt: timestamp,
            lastErrorRedacted: nil, manualRecoveryHintRedacted: "", metadataJSONRedacted: "{}"), expectedFencingToken: intent.fencingToken)
        try store.operationGroups.finish(groupID: intent.id, status: .succeeded, checkpoint: "verified", manualRecoveryHintRedacted: "",
                                         updatedAt: timestamp, metadataJSONRedacted: "{}")
        let verified = try await collect(allowRecording: kind == .recording)
        XCTAssertEqual(verified.first?.state, .stopped)
        XCTAssertEqual(verified.first?.resourceUUID?.uuidString.lowercased(), evidence.resourceUUID)
        adapter.inventoryChanged.withLock { $0 = true }
        let mismatched = try await collect(allowRecording: kind == .recording)
        XCTAssertEqual(mismatched.first?.state, .unavailable)
    }

    #if HOSTWRIGHT_TEST_RUNTIME
    private func recordStoppedContainer(
        store: SQLiteStateStore, identity: RuntimeServiceIdentity, evidence: RuntimeInventoryOwnershipEvidence,
        previousOperation: UUID, stopOperation: UUID, successorFence: UUID
    ) async throws -> RuntimeInventory {
        let directory = URL(fileURLWithPath: store.path).deletingLastPathComponent()
        let recorder = HostwrightTestRecordingRuntime(homeDirectory: directory, useLifecycleBinding: true)
        let capability = try await recorder.capabilitySnapshot().canonicalSHA256
        let desired = DesiredRuntimeService(identity: identity, image: "local/web:latest")
        for action in [PlannedRuntimeActionKind.create, .start, .stop] {
            let stops = action == .stop
            let context = RuntimeMutationContext(providerID: .appleContainerCLI, capabilitySHA256: capability,
                operationID: (stops ? stopOperation : previousOperation).uuidString.lowercased(), resourceUUID: evidence.resourceUUID,
                resourceGeneration: evidence.resourceGeneration, projectResourceUUID: evidence.projectUUID,
                projectGeneration: evidence.projectGeneration, providerGeneration: evidence.providerGeneration,
                fencingToken: stops ? successorFence.uuidString.lowercased() : evidence.fencingToken)
            _ = try await recorder.execute(.init(kind: action, identity: identity, resourceIdentifier: identity.managedResourceIdentifier,
                isDestructive: stops, summary: action.rawValue, desiredService: desired),
                confirmation: .init(confirmed: true, reason: "exact worker teardown fixture", context: context))
        }
        let actions = try await recorder.recordedActions()
        XCTAssertEqual(actions.map(\.kind), ["create", "start", "stop"])
        return try await HostwrightTestRecordingRuntime(homeDirectory: directory, useLifecycleBinding: true).inventory()
    }
    #endif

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
        timestamps: RuntimeContainerTimestamps? = nil, lifecycle: RuntimeInventoryLifecycleState = .running,
        health: RuntimeInventoryHealth = .init(availability: .notConfigured)
    ) throws -> RuntimeInventory {
        let container = RuntimeInventoryContainer(
            runtimeID: runtimeID, name: identifier, imageReference: "local/web:latest", lifecycle: lifecycle,
            health: health,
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
    let readsUntilReplacement = Mutex(0)
    let inventoryReads = Mutex(0)
    let logReads = Mutex(0)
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
        inventoryReads.withLock { $0 += 1 }
        let replace = readsUntilReplacement.withLock { remaining in
            guard remaining > 0 else { return false }
            remaining -= 1
            return remaining == 0
        }
        if replace { inventoryChanged.withLock { $0 = true } }
        return inventoryChanged.withLock { $0 } ? replacement : snapshot
    }

    func logs(for service: ObservedRuntimeService, tail: Int) async throws -> RuntimeLogResult {
        logReads.withLock { $0 += 1 }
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
