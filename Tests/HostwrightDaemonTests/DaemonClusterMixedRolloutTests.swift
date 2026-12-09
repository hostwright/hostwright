import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightCommandTransport
import HostwrightControlPlane
import HostwrightCore
import HostwrightManifest
import HostwrightPolicy
import HostwrightReconciler
import XCTest
@testable import HostwrightDaemon
@testable import HostwrightRuntime
@testable import HostwrightState

final class DaemonClusterMixedRolloutTests: XCTestCase {
    func testTwoConfirmedWavesAcrossControllerAndEnrolledWorker() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("hwmix-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        let workerStore = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        try store.migrate()
        try workerStore.migrate()
        let worker = try MeasuredWorkerLink(controlStore: store)
        let authority = worker.authority
        let workerAuthority = try worker.installMembership(in: workerStore)
        let control = authority.controlNodeUUID
        let roster = ClusterNodeRepository(store: store)
        _ = try await worker.ingestMeasurement(from: workerStore, into: roster, pressureProbe: NominalWorkerPressure())
        try ClusterControlCapacitySampler(store: store).sample()
        let project = try XCTUnwrap(UUID(uuidString: HostwrightResourceUUID.legacy(kind: "project", identifier: "project-mixed-rollout")))
        let operation = UUID()
        let source = try ManifestValidator.validated("""
            version: 3
            project: mixed-rollout
            services:
              web:
                image: local/web:v1
                replicas: 2
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
                update: {strategy: rolling, maxUnavailable: 1, maxSurge: 0}
                scheduling: {disruption: {minAvailable: 1}}
                probes:
                  readiness: {exec: ["/bin/true"], interval: 1s, timeout: 1s}
            """)
        var desired = source
        desired.services[0].image = "local/web:v2"
        let canonical = try ManifestCanonicalEncoder.encode(desired)
        let manifest = root.appendingPathComponent("hostwright.yaml")
        try canonical.write(to: manifest, atomically: true, encoding: .utf8)
        let placements = [control, worker.workerID].enumerated().map {
            ClusterReplicaPlacement(serviceName: "web", replicaIndex: $0.offset, nodeUUID: $0.element, epoch: 1)
        }
        let map = ClusterPlacementMap(projectUUID: project, replicas: placements)
        let inputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: ManifestCanonicalEncoder.encode(source),
            canonicalPlacementMapJSON: String(decoding: ControlPlaneCanonicalJSON.encode(map), as: UTF8.self))
        let local = try await seed(store: store, directory: root.appendingPathComponent("c"), source: source, map: map, inputs: inputs,
                                   replica: placements[0], operation: operation, authority: authority)
        let remote = try await seed(store: workerStore, directory: root.appendingPathComponent("w"), source: source, map: map, inputs: inputs,
                                    replica: placements[1], operation: operation, authority: authority)
        _ = try ClusterWorkerAssignmentJournal(store: workerStore).accept(remote.binding, inputs: inputs, operationUUID: operation,
                                                                          authority: workerAuthority)
        let stamp = ISO8601DateFormatter().string(from: Date())
        let codeHash = String(repeating: "a", count: 40)
        let code = CodeIdentity(teamIdentifier: "TESTTEAM01", signingIdentifier: "mixed-rollout-fixture",
                                codeDirectoryHash: codeHash, validationMode: .installedRequirement)
        try store.controlIdentities.bootstrap(.init(subjectID: "operator", userID: 501, codeIdentity: code,
            declaredBySubjectID: "operator", declaredAt: stamp, updatedAt: stamp))
        try store.rbac.bootstrapDefaultRolesAndOwner(subjectID: "operator", timestamp: stamp)
        let pins = try Dictionary(uniqueKeysWithValues: [control, worker.workerID].map { node in
            let row = try XCTUnwrap(roster.load(nameOrUUID: node.uuidString))
            return (node, ClusterNodeRepository.PlacementPin(name: row.name, metadataDigest: try XCTUnwrap(row.placementMetadataDigest()),
                                                            report: try XCTUnwrap(row.capacity)))
        })
        let journal = ClusterInitialUpJournal(store: store)
        _ = try journal.begin(operation: operation, project: project, planSHA256: authority.authoritySHA256, inputs: inputs,
            options: .init(authority: authority, subject: "operator", timeoutSeconds: 30, parallelism: 1, controlManifestPath: manifest.path),
            assignments: [control: local.binding, worker.workerID: remote.binding], placementPins: pins, authority: authority)
        for node in [control, worker.workerID] {
            try journal.record(operation: operation, project: project, node: node, outcome: .init(status: .executed), authority: authority)
        }
        let workerExecution = DaemonWorkerLifecycleExecution(store: workerStore, environment: remote.environment)
        let collector = ClusterAssignedReadinessCollection(store: workerStore, runtime: remote.environment.runtimeAdapterForProvider,
            probe: { try await workerExecution.readiness.sample($0) })
        let logTargets = try zip(placements, [local.binding, remote.binding]).map { replica, binding in
            try ClusterDependencyTarget(projectUUID: project, nodeUUID: replica.nodeUUID,
                placementID: XCTUnwrap(UUID(uuidString: replica.placementID(projectUUID: project))),
                placementEpoch: replica.epoch, assignmentGeneration: binding.generation)
        }
        let localCollector = ClusterAssignedReadinessCollection(store: store, runtime: local.environment.runtimeAdapterForProvider)
        let localStatus = try XCTUnwrap(journal.projectStatus(project: project, authority: authority))
        let localLogs = try await localCollector.controlReplicaLogs(logTargets[0], expected: localStatus, lineLimit: 1,
            authority: authority, authorize: {})
        let workerLogs = try await collector.replicaLogs(logTargets[1], binding: remote.binding, operationUUID: operation,
            lineLimit: 1, authority: workerAuthority, authorize: {})
        let expectedLogs = ClusterReplicaLogRead.tail(try ClusterReplicaLogTail(lineLimit: 1, raw: "web started\n"))
        XCTAssertEqual(localLogs, expectedLogs)
        XCTAssertEqual(workerLogs, expectedLogs)
        for node in [local, remote] {
            let probes = await node.probe.probes()
            XCTAssertTrue(probes.isEmpty, "Reading logs ran a readiness probe on \(node.predecessor)")
        }
        try await worker.withSession(workerStore: workerStore, planRollingUpdate: { request, _ in
            try await ClusterWorkerRollingUpdatePlanning.plan(request, authority: workerAuthority, store: workerStore,
                                                               runtime: remote.environment.runtimeAdapterForProvider)
        }, prepareRollingUpdate: { request, _, requireLive in
            let prepared = try await ClusterWorkerRollingUpdatePlanning.prepare(request.plan, authorization: request.authorization,
                authority: workerAuthority, store: workerStore, runtime: remote.environment.runtimeAdapterForProvider, requireLiveSession: requireLive)
            return .init(planSHA256: prepared.authorization.planSHA256, previousResourceUUID: request.authorization.dispatch.previousResourceUUID,
                         replacementResourceUUID: request.authorization.dispatch.replacementResourceUUID)
        }, executeRollingUpdate: { request, _, requireLive in
            try await workerExecution.executeRollingUpdate(request, authority: workerAuthority, requireLiveSession: requireLive)
        }, collectReadiness: { request, _ in
            try await collector.collect(request.targets, binding: request.binding, operationUUID: request.operationUUID,
                authority: workerAuthority)
        }, observeReplicas: { request, _ in
            try await collector.observeReplicas(request.targets, binding: request.binding, operationUUID: request.operationUUID,
                authority: workerAuthority)
        }) { session, _ in
            let links = DaemonClusterControlLinks()
            let link = DaemonClusterControlLinks.Link(target: .init(nodeUUID: worker.workerID, address: "127.0.0.1:4431",
                serverSHA256: session.worker.certificateSHA256), authority: authority, session: session)
            try links.register(link, repository: ClusterWorkerRemovalRepository(store: store))
            defer { links.discard(link) }
            let actor = LocalSubject(identifier: "operator", userID: 501, codeIdentityHash: codeHash)
            func run(_ phase: [String], store: SQLiteStateStore) async throws -> [String: Any] {
                let arguments = ["update", manifest.path, "--cluster"] + phase + ["--parallelism", "1", "--json"]
                guard case .lifecycle(let options) = try CLICommand.parse(arguments: arguments) else {
                    throw ClusterAssignmentStateError.invalidBinding
                }
                let route = try CLIControlRoute.classify(arguments: arguments)
                    .withAuthorizationScope(.init(projectIdentifier: project.uuidString.lowercased(), resourceIdentifier: nil))
                let request = ControlRequestEnvelope(requestID: UUID().uuidString, operation: route.operation,
                    timeoutMilliseconds: 30_000, body: route.requestBody())
                let auth = DaemonClusterInitialUpAuthorization(store: store, rbac: RBACAuthorizationEngine(repository: store.rbac),
                    admission: AdmissionPolicyEngine(repository: store.admission))
                let command = DaemonClusterLifecycleCommand(store: store, links: links, authorization: auth,
                                                           controlEnvironment: { _ in local.environment })
                let result = try await command.run(options, text: canonical, subject: "operator", caller: .init(request: request, actor: actor))
                XCTAssertEqual(result.exitCode, 0, result.standardOutput + result.standardError)
                return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.standardOutput.utf8)) as? [String: Any])
            }
            let reopened = SQLiteStateStore(configuration: store.configuration)
            let status = DaemonClusterProjectStatus(store: reopened, links: links, controlRuntime: local.environment.runtimeAdapterForProvider)
            guard case .clusterProjectStatus(let statusOptions) = try CLICommand.parse(arguments: [
                "status", "--cluster", "--project", project.uuidString.lowercased(), "--json"
            ]) else { throw ClusterAssignmentStateError.invalidBinding }
            @Sendable func instances(stopped: UUID? = nil) async throws -> [UUID: UUID] {
                let report = try await status.run(statusOptions, authorize: {})
                let page = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(report.standardOutput.utf8)) as? [String: Any])
                let replicas = try XCTUnwrap(page["replicas"] as? [[String: Any]])
                let pairs = try replicas.map { replica -> (UUID, UUID) in
                    XCTAssertEqual(replica["observationStatus"] as? String, "observed")
                    let sample = try XCTUnwrap(replica["observation"] as? [String: Any])
                    let node = try XCTUnwrap((replica["nodeUUID"] as? String).flatMap(UUID.init(uuidString:)))
                    XCTAssertEqual(sample["lifecycle"] as? String, node == stopped ? "stopped" : "running")
                    XCTAssertEqual(sample["readiness"] as? String, node == stopped ? nil : "configured-probe")
                    return (node, try XCTUnwrap((sample["runtimeInstanceUUID"] as? String).flatMap(UUID.init(uuidString:))))
                }
                XCTAssertEqual(Set(pairs.map(\.0)), Set([control, worker.workerID]))
                return Dictionary(uniqueKeysWithValues: pairs)
            }
            var before = try await instances()
            XCTAssertEqual(before, [control: local.predecessor, worker.workerID: remote.predecessor])
            for replica in placements {
                let preview = try await run(["--dry-run"], store: reopened)
                let approval = try XCTUnwrap(preview["confirmationPlanSHA256"] as? String)
                let wave = try XCTUnwrap(preview["wave"] as? [String: Any])
                let nodes = try XCTUnwrap(wave["workers"] as? [[String: Any]])
                XCTAssertEqual(nodes.compactMap { ($0["nodeUUID"] as? String).flatMap(UUID.init(uuidString:)) }, [replica.nodeUUID])
                let originalInstances = before
                let target = replica.nodeUUID == control ? local : remote
                await target.probe.inspectBeforeCreate {
                    let during = try await instances(stopped: replica.nodeUUID)
                    XCTAssertEqual(during, originalInstances)
                }
                let result = try await run(["--confirm-plan", approval], store: reopened)
                XCTAssertEqual(result["status"] as? String, "completed")
                XCTAssertEqual((result["completedPlacementIDs"] as? [String])?.map { $0.lowercased() }, [replica.placementID(projectUUID: project)])
                let after = try await instances()
                let changed = after.keys.filter { after[$0] != before[$0] }
                XCTAssertEqual(Set(changed), [replica.nodeUUID])
                before = after
            }
            let final = try await run(["--dry-run"], store: reopened)
            XCTAssertEqual((final["wave"] as? [String: Any])?["status"] as? String, "unchanged")
            XCTAssertNil(final["confirmationPlanSHA256"])
        }
        for node in [local, remote] {
            let deletes = await node.probe.deletes()
            let starts = await node.probe.starts()
            let probes = await node.probe.probes()
            XCTAssertEqual(deletes, [node.predecessor])
            XCTAssertEqual(starts.count, 1)
            XCTAssertEqual(Set(probes), Set([node.predecessor] + starts))
        }
    }

    func testMixedScaleDownResumesLostControllerDeleteWithoutRetiringWorker() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("hwr-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        let workerStore = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        try store.migrate()
        try workerStore.migrate()
        let worker = try MeasuredWorkerLink(controlStore: store)
        let authority = worker.authority
        let workerAuthority = try worker.installMembership(in: workerStore)
        let control = authority.controlNodeUUID
        let roster = ClusterNodeRepository(store: store)
        _ = try await worker.ingestMeasurement(from: workerStore, into: roster, pressureProbe: NominalWorkerPressure())
        try ClusterControlCapacitySampler(store: store).sample()
        let project = try XCTUnwrap(UUID(uuidString: HostwrightResourceUUID.legacy(kind: "project", identifier: "project-mixed-rollout")))
        let operation = UUID()
        let source = try ManifestValidator.validated("""
            version: 3
            project: mixed-rollout
            services:
              web:
                image: local/web:v1
                replicas: 2
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
            """)
        var desired = source
        desired.services[0].replicas = 1
        let canonical = try ManifestCanonicalEncoder.encode(desired)
        let path = root.appendingPathComponent("hostwright.yaml")
        try canonical.write(to: path, atomically: true, encoding: .utf8)
        let placements = [worker.workerID, control].enumerated().map {
            ClusterReplicaPlacement(serviceName: "web", replicaIndex: $0.offset, nodeUUID: $0.element, epoch: 1)
        }
        let map = ClusterPlacementMap(projectUUID: project, replicas: placements)
        let inputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: ManifestCanonicalEncoder.encode(source),
            canonicalPlacementMapJSON: String(decoding: ControlPlaneCanonicalJSON.encode(map), as: UTF8.self))
        let local = try await seed(store: store, directory: root.appendingPathComponent("c"), source: source, map: map, inputs: inputs,
            replica: placements[1], operation: operation, authority: authority, retirementOnly: true)
        let remote = try await seed(store: workerStore, directory: root.appendingPathComponent("w"), source: source, map: map, inputs: inputs,
            replica: placements[0], operation: operation, authority: authority)
        _ = try ClusterWorkerAssignmentJournal(store: workerStore).accept(remote.binding, inputs: inputs, operationUUID: operation,
            authority: workerAuthority)
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let code = CodeIdentity(teamIdentifier: "TESTTEAM01", signingIdentifier: "mixed-retirement-fixture",
            codeDirectoryHash: String(repeating: "a", count: 40), validationMode: .installedRequirement)
        let actor = LocalSubject(identifier: "operator", userID: 501, codeIdentityHash: code.codeDirectoryHash)
        try store.controlIdentities.bootstrap(.init(subjectID: actor.identifier, userID: actor.userID, codeIdentity: code,
            declaredBySubjectID: actor.identifier, declaredAt: timestamp, updatedAt: timestamp))
        try store.rbac.bootstrapDefaultRolesAndOwner(subjectID: actor.identifier, timestamp: timestamp)
        let pins = try Dictionary(uniqueKeysWithValues: [control, worker.workerID].map { node in
            let row = try XCTUnwrap(roster.load(nameOrUUID: node.uuidString))
            return (node, ClusterNodeRepository.PlacementPin(name: row.name, metadataDigest: try XCTUnwrap(row.placementMetadataDigest()),
                report: try XCTUnwrap(row.capacity)))
        })
        let journal = ClusterInitialUpJournal(store: store)
        _ = try journal.begin(operation: operation, project: project, planSHA256: authority.authoritySHA256, inputs: inputs,
            options: .init(authority: authority, subject: actor.identifier, timeoutSeconds: 30, parallelism: 1, controlManifestPath: path.path),
            assignments: [control: local.binding, worker.workerID: remote.binding], placementPins: pins, authority: authority)
        for node in [control, worker.workerID] {
            try journal.record(operation: operation, project: project, node: node, outcome: .init(status: .executed), authority: authority)
        }
        let workerExecution = DaemonWorkerLifecycleExecution(store: workerStore, environment: remote.environment)
        let auditKey = InMemoryAuditSigningKeyStore()
        try await worker.withTransport(workerStore: workerStore, planSlice: { request, _ in
            let stop = try XCTUnwrap(request.supersededStop)
            return try await ClusterWorkerSupersededStop(store: workerStore, environment: remote.environment).preview(
                XCTUnwrap(request.offer), operation: request.operationUUID, predecessor: stop.predecessor,
                previousOperation: stop.previousOperationUUID, timeoutSeconds: request.timeoutSeconds, authority: workerAuthority,
                retiresLocalPlacements: true).planSHA256
        }, executeSlice: { request, digest, _, requireLive in
            try await workerExecution.execute(request, confirmation: digest, options: .init(command: .stop, dryRun: false), authority: workerAuthority,
                requireLiveSession: requireLive)
        }, workerExecutionAudit: TamperEvidentAuditTrail(store: workerStore, keyStore: InMemoryAuditSigningKeyStore())) { session, _, _, _ in
            let links = DaemonClusterControlLinks()
            let link = DaemonClusterControlLinks.Link(target: .init(nodeUUID: worker.workerID, address: "127.0.0.1:4431",
                serverSHA256: session.worker.certificateSHA256), authority: authority, session: session)
            try links.register(link, repository: ClusterWorkerRemovalRepository(store: store))
            defer { links.discard(link) }
            func run(_ phase: [String], state: SQLiteStateStore) async throws -> CLIRunResult {
                let arguments = ["up", path.path, "--cluster", "--json"] + phase
                guard case .lifecycle(let options) = try CLICommand.parse(arguments: arguments) else {
                    throw ClusterAssignmentStateError.invalidBinding
                }
                let route = try CLIControlRoute.classify(arguments: arguments).withAuthorizationScope(
                    .init(projectIdentifier: project.uuidString.lowercased(), resourceIdentifier: nil))
                let request = ControlRequestEnvelope(requestID: UUID().uuidString, operation: route.operation,
                    timeoutMilliseconds: 30_000, body: route.requestBody())
                let auth = DaemonClusterInitialUpAuthorization(store: state, rbac: RBACAuthorizationEngine(repository: state.rbac),
                    admission: AdmissionPolicyEngine(repository: state.admission))
                return try await DaemonClusterLifecycleCommand(store: state, links: links, authorization: auth,
                    controlEnvironment: { _ in local.environment }, auditRecorder: TamperEvidentAuditTrail(store: state, keyStore: auditKey))
                    .run(options, text: canonical, subject: actor.identifier, caller: .init(request: request, actor: actor))
            }
            let preview = try await run(["--dry-run"], state: store)
            XCTAssertEqual(preview.exitCode, 0)
            let output = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(preview.standardOutput.utf8)) as? [String: Any])
            let confirmation = try XCTUnwrap(output["clusterPlanSHA256"] as? String)
            let lost = try await run(["--confirm-plan", confirmation], state: store)
            XCTAssertEqual(lost.exitCode, CLIExitCode.partialFailure.rawValue, lost.standardOutput + lost.standardError)
            let firstDeletes = await local.probe.deletes()
            XCTAssertEqual(firstDeletes, [local.predecessor])
            XCTAssertEqual(try journal.load(project: project)?.operationUUID, operation)
            let reopened = SQLiteStateStore(configuration: store.configuration)
            for _ in 0..<2 {
                let result = try await run(["--confirm-plan", confirmation], state: reopened)
                XCTAssertEqual(result.exitCode, 0, result.standardOutput + result.standardError)
            }
            let current = try XCTUnwrap(ClusterInitialUpJournal(store: reopened).load(project: project))
            XCTAssertEqual(Set(current.assignments.keys), [worker.workerID])
            XCTAssertEqual(current.assignments[worker.workerID]?.generation, 2)
            let deletes = await local.probe.deletes()
            let workerStops = await remote.probe.stops()
            XCTAssertEqual(deletes, [local.predecessor])
            XCTAssertTrue(workerStops.isEmpty)
            XCTAssertTrue(try reopened.ownership.clusterContainers(projectUUID: project, nodeUUID: control).isEmpty)
            let runtime = try remote.environment.runtimeAdapterForProvider(.appleContainerization)
            let inventory = try await runtime.inventory()
            XCTAssertEqual(inventory.containers.map(\.runtimeID), [remote.predecessor.uuidString.lowercased()])
        }
    }

    private struct Node {
        let binding: ClusterAssignmentBinding
        let environment: CLIEnvironment
        let probe: RolloutNativeStopProbe
        let predecessor: UUID
    }

    private func seed(
        store: SQLiteStateStore, directory: URL, source: HostwrightManifest, map: ClusterPlacementMap, inputs: ClusterAssignmentRecoveryInputs,
        replica: ClusterReplicaPlacement, operation: UUID, authority: ClusterWorkerRemovalAuthority, retirementOnly: Bool = false
    ) async throws -> Node {
        let project = map.projectUUID
        let projectID = "project-mixed-rollout"
        let fence = UUID()
        let instance = UUID()
        let slice = try ManifestRuntimeMapper.mapClusterSlice(source, placements: map, nodeUUID: replica.nodeUUID,
            controlNodeUUID: authority.controlNodeUUID, schedulerAdmissionValidated: true)
        let service = try XCTUnwrap(slice.mapping.desiredState.services.first)
        let placement = try XCTUnwrap(slice.ownershipPlacements()[service.identity])
        let identifier = service.identity.managedResourceIdentifier
        let provider = RuntimeProviderID.appleContainerization
        let stamp = ISO8601DateFormatter().string(from: Date())
        let projectKey = project.uuidString.lowercased()
        let owner = OwnershipRecord(id: UUID().uuidString.lowercased(), resourceIdentifier: identifier, resourceType: "container",
            projectID: projectID, serviceName: "web", runtimeAdapter: provider.rawValue, createdAt: stamp, observedAt: stamp,
            cleanupEligible: true, metadataJSONRedacted: "{}", identityVersion: RuntimeManagedResourceIdentity.currentVersion,
            resourceUUID: placement.placementID.uuidString.lowercased(), projectResourceUUID: projectKey,
            fencingToken: fence.uuidString.lowercased(), clusterPlacement: placement)
        try store.desiredStates.registerProjectForAdmission(.init(id: projectID, name: "mixed-rollout", manifestPath: nil,
            manifestHash: inputs.manifestSHA256, createdAt: stamp, updatedAt: stamp, resourceUUID: projectKey, manifestVersion: 3,
            mutationProvider: provider.rawValue, providerGeneration: 1))
        try store.ownership.upsert(owner)
        let native = RuntimeInventoryContainer(runtimeID: instance.uuidString.lowercased(), name: identifier, imageReference: service.image,
            lifecycle: .running, health: .init(availability: .available, state: .healthy),
            labels: RuntimeManagedResourceIdentity.labels(for: service.identity).map { .init(key: $0.key, value: $0.value) },
            ownership: .init(resourceUUID: owner.resourceUUID, projectUUID: projectKey, resourceGeneration: 1, projectGeneration: 1,
                providerID: provider, providerGeneration: 1, fencingToken: owner.fencingToken),
            initConfiguration: .init(executable: "/bin/true", arguments: [], environment: []), ports: [], mounts: [], networks: [], services: [])
        let planning = try RolloutPlanningRuntime(container: native, supportsNativeProbes: true)
        let capability = try await planning.capabilitySnapshot()
        let create = try LifecyclePlanNode(key: "web.create", action: .create, serviceName: "web", resourceIdentifier: identifier,
            resourceUUID: owner.resourceUUID, resourceGeneration: 1, fencingToken: owner.fencingToken,
            desiredSpecificationJSONRedacted: LifecycleRevisionCodec.redactedDesiredJSON(for: service), clusterPlacement: placement)
        let plan = try LifecyclePlan(command: .up, projectID: projectID, projectName: "mixed-rollout", projectResourceUUID: projectKey,
            projectGeneration: 1, providerID: provider, providerGeneration: 1, manifestSHA256: inputs.manifestSHA256,
            observationSHA256: authority.authoritySHA256, capabilitySHA256: capability.canonicalSHA256, nodes: [create],
            clusterScope: .init(nodeUUID: replica.nodeUUID, assignmentGeneration: 1, placementMapSHA256: inputs.placementMapSHA256,
                fencingToken: fence, operationUUID: operation, remoteGates: []))
        let binding = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: project, generation: 1, fencingToken: fence, inputs: inputs)
            .confirmed(nodePlanSHA256: plan.planSHA256)
        let group = try OperationGroupRecord(id: UUID().uuidString.lowercased(), operationID: operation.uuidString.lowercased(),
            groupKind: "lifecycle-v1", projectID: projectID, serviceName: nil, plannedActionType: "up", status: .succeeded,
            groupIdempotencyKey: plan.planSHA256, planHash: plan.planSHA256, checkpoint: "verified", lockOwner: nil, lockExpiresAt: nil,
            rollbackAvailable: false, manualRecoveryHintRedacted: "", createdAt: stamp, updatedAt: stamp, metadataJSONRedacted: "{}",
            fencingToken: owner.fencingToken, intentJSONRedacted: LifecyclePersistedIntentCodec.encode(plan))
        try store.withValidatedConnection { try store.operationGroups.insert(group, on: $0) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let helper = directory.appendingPathComponent("hostwright-containerization-helper")
        let config = directory.appendingPathComponent("containerization-helper.json")
        XCTAssertTrue(FileManager.default.createFile(atPath: helper.path, contents: Data("fixture".utf8), attributes: [.posixPermissions: 0o700]))
        XCTAssertTrue(FileManager.default.createFile(atPath: config.path, contents: Data("{}".utf8), attributes: [.posixPermissions: 0o600]))
        let helperConfig = try ContainerizationHelperClientConfiguration(executableURL: helper, configurationURL: config,
            runtimeDirectoryURL: directory.appendingPathComponent("runtime", isDirectory: true))
        let tag = try await planning.localImageEvidence(for: "local/web:v2")
        let locked = try await planning.localImageEvidence(for: "local/web@\(tag.descriptorDigest)")
        let probe = RolloutNativeStopProbe(container: native, snapshot: capability, evidence: locked, tagEvidence: tag, retirementOnly: retirementOnly)
        let transport = ContainerizationHelperClientTransport { frame, _, _, _ in try await probe.exchange(frame) }
        let launcher = ContainerizationHelperProcessLauncher { _ in throw ClusterAssignmentStateError.invalidAuthority }
        let adapter = AppleContainerizationRuntimeAdapter(client: .init(configuration: helperConfig, launcher: launcher, transport: transport))
        var environment = CLIEnvironment.live
        environment.runtimeAdapterForProvider = { _ in adapter }
        environment.localPathResolution = { _ in
            try HostwrightLocalPathResolver.resolve(explicitStateDatabasePath: store.path, homeDirectory: directory.path, environment: [:])
        }
        return .init(binding: binding, environment: environment, probe: probe, predecessor: instance)
    }
}
