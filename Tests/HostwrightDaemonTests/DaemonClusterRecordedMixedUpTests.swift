#if HOSTWRIGHT_TEST_RUNTIME
import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightCommandTransport
import HostwrightControlPlane
import HostwrightCore
import HostwrightObservability
import HostwrightPolicy
import HostwrightReconciler
import HostwrightScheduler
@testable import HostwrightDaemon
@testable import HostwrightState
import XCTest

final class DaemonClusterRecordedMixedUpTests: XCTestCase {
    func testConfirmedMixedUpReplaysAndReportsTheWorkerStoppedAfterDown() async throws {
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("hw-recorded-mixed-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let reference = "registry.invalid/web@sha256:" + String(repeating: "a", count: 64)
        let stateless = """
            version: 3
            project: mixed-recording
            imagePolicy: require-digest
            services:
              web:
                image: \(reference)
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
            """
        func makeNode(_ name: String, arguments: [String] = []) throws -> HostwrightTestRuntimeCommand.Node {
            let home = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let manifest = home.appendingPathComponent("hostwright.yaml")
            try stateless.write(to: manifest, atomically: true, encoding: .utf8)
            return try HostwrightTestRuntimeCommand.node(arguments: ["--node-home", home.path, "--foreground", "--config", manifest.path] + arguments)
        }
        let control = try makeNode("control")
        let worker = try makeNode("worker", arguments: ["--role", "worker", "--cluster-bind-interface", "lo0",
            "--cluster-bind-address", "127.0.0.1", "--cluster-bind-port", "8443", "--cluster-allow-peer", "127.0.0.1/32"])
        let controlStore = SQLiteStateStore(configuration: control.configuration.stateStoreConfiguration)
        let workerStore = SQLiteStateStore(configuration: worker.configuration.stateStoreConfiguration)
        try controlStore.migrate()
        try workerStore.migrate()
        let fixture = try MeasuredWorkerLink(controlStore: controlStore)
        let authority = fixture.authority
        try ClusterNodeRepository(store: controlStore).metadata.apply(
            .label(key: "pool", value: "portable"), to: fixture.workerID)
        try workerStore.withValidatedConnection { connection in
            try connection.run("""
                INSERT INTO cluster_membership (singleton, cluster_uuid, node_uuid, control_node_uuid, ca_certificate_sha256,
                    certificate_generation, membership_epoch) VALUES (1, ?, ?, ?, ?, ?, ?)
                """, bindings: [.text(authority.clusterUUID.uuidString.lowercased()), .text(fixture.workerID.uuidString.lowercased()),
                    .text(authority.controlNodeUUID.uuidString.lowercased()), .text(authority.authoritySHA256),
                    .int64(authority.authorityGeneration), .int64(authority.membershipEpoch)])
        }
        let workerAuthority = try ClusterWorkerAssignmentAuthority(clusterUUID: authority.clusterUUID, nodeUUID: fixture.workerID,
            controlNodeUUID: authority.controlNodeUUID, caSHA256: authority.authoritySHA256,
            certificateGeneration: authority.authorityGeneration, membershipEpoch: authority.membershipEpoch,
            controlRelease: HostwrightIdentity.version, expiresAt: Date().addingTimeInterval(90))
        let probe = NominalWorkerPressure()
        let subject = "mixed-recording-operator"
        let peer = CodeIdentity(teamIdentifier: "TESTTEAM01", signingIdentifier: "hostwright-mixed-recording",
            codeDirectoryHash: String(repeating: "a", count: 40), validationMode: .installedRequirement)
        let timestamp = ISO8601DateFormatter().string(from: Date())
        for store in [controlStore, workerStore] {
            try store.controlIdentities.bootstrap(.init(subjectID: subject, userID: 501, codeIdentity: peer,
                declaredBySubjectID: subject, declaredAt: timestamp, updatedAt: timestamp))
            try store.rbac.bootstrapDefaultRolesAndOwner(subjectID: subject, timestamp: timestamp)
        }
        func environment(for node: HostwrightTestRuntimeCommand.Node, store: SQLiteStateStore, nodeID: UUID) -> CLIEnvironment {
            var environment = node.environment
            environment.clusterWorkerResetRuntimeMode = .isolatedRecording
            let sampler = ClusterControlCapacitySampler(store: store)
            environment.lifecycleScheduler = LifecycleSchedulerContext(subjectID: subject) {
                let now = Date()
                let pressure = SchedulerPressureAuthorityCoordinator(probe: probe, repository: store.schedulerAdmissions, clock: { now })
                let report = try sampler.measure(nodeID: nodeID, now: now, pressure: pressure)
                let digest = String(repeating: "b", count: 64)
                return .init(capacity: report.capacity, pressure: report.pressure, configDigest: digest,
                             profileDigest: digest, labels: ["hostwright.io/architecture": "arm64"], observedAt: now)
            }
            return environment
        }
        let controlEnvironment = environment(for: control, store: controlStore, nodeID: authority.controlNodeUUID)
        let workerEnvironment = environment(for: worker, store: workerStore, nodeID: fixture.workerID)
        let workerPlanner = ClusterWorkerLifecyclePlanning(environment: workerEnvironment)
        let workerStatus = ClusterAssignedReadinessCollection(store: workerStore, runtime: workerEnvironment.runtimeAdapterForProvider,
                                                              allowRecordingInventory: true)
        let links = DaemonClusterControlLinks()
        let controlReadAudit = TamperEvidentAuditTrail(store: controlStore, keyStore: InMemoryAuditSigningKeyStore())
        let workerReadAudit = TamperEvidentAuditTrail(store: workerStore, keyStore: InMemoryAuditSigningKeyStore())
        let actor = LocalSubject(identifier: subject, userID: 501, codeIdentityHash: peer.codeDirectoryHash)
        let controller = DaemonClusterLifecycleCommand(store: controlStore, links: links,
            controlEnvironment: { _ in controlEnvironment }, placementPressureProbe: probe)
        let bind = root.appendingPathComponent("control/data", isDirectory: true)
        try FileManager.default.createDirectory(at: bind, withIntermediateDirectories: false)
        let manifest = stateless + "\n" + """
                scheduling:
                  requiredAffinity:
                    - {key: hostwright.io/node, operator: in, values: [measured-worker-0]}
                    - {key: pool, operator: in, values: [portable]}
              bound:
                image: \(reference)
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
                volumes:
                  - {type: bind, source: ./data, target: /data, readOnly: true}
            """
        @Sendable func workerOptions(_ request: ClusterWorkerPlanSliceRequest, confirmation: String?) -> LifecycleCLIOptions {
            .init(command: request.command == .down ? .down : .up, stateDatabasePath: workerStore.path, confirmationPlanSHA256: confirmation,
                dryRun: confirmation == nil, timeoutSeconds: request.timeoutSeconds, parallelism: request.parallelism)
        }
        struct Preview: Decodable {
            let clusterPlanSHA256: String
            let operationUUID: UUID
            let projectUUID: UUID
            let placement: ClusterPlacementMap
        }
        try await fixture.withTransport(workerStore: workerStore, recordLinkEvents: true, planSlice: { request, handoff in
            XCTAssertEqual(handoff.nodeID, ClusterNodeID(uuid: authority.controlNodeUUID))
            do {
                let options = workerOptions(request, confirmation: nil)
                let offer = try XCTUnwrap(request.offer)
                if let down = request.down {
                    return try workerPlanner.previewDown(options: options, offer: offer, operationUUID: request.operationUUID,
                        assignmentGenerations: request.assignmentGenerations, predecessor: down.predecessor,
                        previousOperation: down.previousOperationUUID, scheduleSHA256: down.scheduleSHA256, authority: workerAuthority).planSHA256
                }
                return try workerPlanner.preview(options: options, offer: offer,
                    operationUUID: request.operationUUID, assignmentGenerations: request.assignmentGenerations,
                    authority: workerAuthority).planSHA256
            } catch {
                XCTFail("Worker preview failed: \(error)")
                throw error
            }
        }, executeSlice: { request, confirmation, _, requireLiveSession in
            do {
                let options = workerOptions(request, confirmation: confirmation)
                let offer = try XCTUnwrap(request.offer)
                let result: LifecycleSagaExecutionResult
                if let down = request.down {
                    result = try await workerPlanner.executeDownOffer(options: options, offer: offer, operationUUID: request.operationUUID,
                        assignmentGenerations: request.assignmentGenerations, previousOperation: down.previousOperationUUID,
                        scheduleSHA256: down.scheduleSHA256, wave: .init(predecessor: down.predecessor, index: XCTUnwrap(down.wave)),
                        authority: workerAuthority, requireLiveSession: requireLiveSession)
                } else {
                    result = try await workerPlanner.executeOffer(options: options, offer: offer, operationUUID: request.operationUUID,
                        assignmentGenerations: request.assignmentGenerations, authority: workerAuthority, requireLiveSession: requireLiveSession)
                }
                return try DaemonWorkerLifecycleExecution.sliceResult(result, operation: request.operationUUID, store: workerStore)
            } catch {
                XCTFail("Worker execution failed: \(error)")
                throw error
            }
        }, collectReadiness: { request, handoff in
            XCTAssertEqual(handoff.nodeID, ClusterNodeID(uuid: authority.controlNodeUUID))
            return try await workerStatus.collect(request.targets, binding: request.binding,
                operationUUID: request.operationUUID, authority: workerAuthority)
        }, observeReplicas: { request, handoff in
            XCTAssertEqual(handoff.nodeID, ClusterNodeID(uuid: authority.controlNodeUUID))
            do {
                return try await workerStatus.observeReplicas(request.targets, binding: request.binding,
                    operationUUID: request.operationUUID, authority: workerAuthority)
            } catch {
                let group = try workerStore.operationGroups.latest(groupIdempotencyKey: request.binding.nodePlanSHA256)
                XCTFail("Worker status failed: \(error), group=\(String(describing: group?.status)) checkpoint=\(group?.checkpoint ?? "none")")
                throw error
            }
        }, readReplicaLogs: { query, handoff, requireLive in
            XCTAssertEqual(handoff.nodeID, ClusterNodeID(uuid: authority.controlNodeUUID))
            return try await DaemonClusterReplicaLogs.workerRead(query, authority: workerAuthority,
                collector: workerStatus, audit: workerReadAudit, authorize: requireLive)
        }, collectEvents: { query, handoff, operation in
            XCTAssertEqual(handoff.nodeID, ClusterNodeID(uuid: authority.controlNodeUUID))
            return try DaemonClusterRemoteEvents.workerPage(query, store: workerStore, operationUUID: operation)
        }, pressureProbe: probe) { session, timeout, _, _ in
            let link = DaemonClusterControlLinks.Link(target: .init(nodeUUID: fixture.workerID, address: "127.0.0.1:4431",
                serverSHA256: session.worker.certificateSHA256), authority: authority, session: session, events: controlStore.events)
            let roster = ClusterNodeRepository(store: controlStore)
            let sampleStart = ContinuousClock.now
            _ = try await DaemonClusterHeartbeats.registerMeasuredLink(link, repository: .init(store: controlStore),
                roster: roster, links: links, events: controlStore.events, timeout: timeout, sampleAt: sampleStart)
            defer { links.discard(link) }
            _ = try await DaemonClusterHeartbeats.receiveHeartbeat(link, roster: roster, links: links, events: controlStore.events,
                timeout: timeout, sampleAt: sampleStart.advanced(by: .seconds(60)))
            let path = control.configuration.configPath
            let dryRun = try await controller.run(.init(command: .up, manifestPath: path, dryRun: true, cluster: true, output: .json),
                text: manifest, subject: subject)
            let preview = try JSONDecoder().decode(Preview.self, from: Data(dryRun.standardOutput.utf8))
            XCTAssertEqual(Dictionary(uniqueKeysWithValues: preview.placement.replicas.map { ($0.serviceName, $0.nodeUUID) }),
                ["bound": authority.controlNodeUUID, "web": fixture.workerID])
            let confirm = LifecycleCLIOptions(command: .up, manifestPath: path, confirmationPlanSHA256: preview.clusterPlanSHA256,
                dryRun: false, cluster: true, output: .json)
            let result = try await controller.run(confirm, text: manifest, subject: subject)
            XCTAssertEqual(result.exitCode, 0, result.standardOutput + result.standardError)
            let journal = try XCTUnwrap(ClusterInitialUpJournal(store: controlStore).load(project: preview.projectUUID))
            XCTAssertEqual(journal.operationUUID, preview.operationUUID)
            XCTAssertEqual(journal.outcomes.mapValues(\.status), [authority.controlNodeUUID: .executed, fixture.workerID: .executed])
            let replay = try await controller.run(confirm, text: manifest, subject: subject)
            XCTAssertEqual(replay.exitCode, 0, replay.standardError)
            let local = try await control.runtime.recordedActions()
            let remote = try await worker.runtime.recordedActions()
            XCTAssertEqual(local.map(\.service), ["bound", "bound"])
            XCTAssertEqual(remote.map(\.service), ["web", "web"])
            XCTAssertEqual(local.map(\.kind), ["create", "start"])
            XCTAssertEqual(remote.map(\.kind), ["create", "start"])

            struct WorkerPage: Decodable {
                struct Replica: Decodable {
                    let nodeUUID: UUID
                    let observationStatus: String
                    let observation: ClusterReplicaObservation.Native?
                }
                let operationUUID: UUID
                let operationKind: String
                let replicas: [Replica]
            }
            func status(_ state: SQLiteStateStore) throws -> WorkerPage {
                let handler = DaemonClusterProjectStatus(store: state, links: links)
                let auth = DaemonClusterInitialUpAuthorization(store: state, rbac: RBACAuthorizationEngine(repository: state.rbac),
                    admission: AdmissionPolicyEngine(repository: state.admission))
                let arguments = ["status", "--cluster", "--project", preview.projectUUID.uuidString, "--json"]
                let route = try CLIControlRoute.classify(arguments: arguments)
                let request = ControlRequestEnvelope(protocolRevision: .current, requestID: UUID().uuidString.lowercased(),
                    operation: route.operation, timeoutMilliseconds: 10_000, body: route.requestBody())
                var environment = controlEnvironment.authorizingClusterLifecycle(as: subject, caller: .init(request: request, actor: actor))
                environment.clusterProjectStatus = { options, caller in
                    try await handler.run(options, subject: caller.actor.identifier,
                                          authorize: auth.projectStatusFence(options, caller: caller))
                }
                let prepared = try XCTUnwrap(CLIControlCommandExecutor.prepare(request: request, environment: environment))
                let result = try CLIControlResultContract.result(from: CLIControlCommandExecutor.execute(prepared: prepared))
                XCTAssertEqual(result.exitCode, 0, result.standardError)
                return try JSONDecoder().decode(WorkerPage.self, from: Data(result.standardOutput.utf8))
            }
            let runningPage = try status(controlStore)
            XCTAssertEqual(runningPage.operationUUID, preview.operationUUID)
            let running = try XCTUnwrap(runningPage.replicas.first { $0.nodeUUID == fixture.workerID })
            XCTAssertEqual(running.observationStatus, "observed")
            XCTAssertEqual(running.observation?.lifecycle, .running)

            let logs = try replicaLogs(store: controlStore, project: preview.projectUUID, links: links, actor: actor,
                                       controlEnvironment: controlEnvironment, audit: controlReadAudit)
            try requireWorkerLog(logs, node: fixture.workerID, operation: preview.operationUUID)
            try await DaemonClusterRemoteEvents(store: controlStore, links: links).collect(link)
            let initialEvents = try ClusterRemoteEventRepository(store: controlStore).retainedPage(
                node: fixture.workerID, after: nil, pageSize: 32
            )
            let upOperations = initialEvents.events.filter { $0.clusterOperationUUID == preview.operationUUID }
            XCTAssertEqual(upOperations.map(\.event.type), [
                ClusterEventKind.assignmentAccepted.rawValue, ClusterEventKind.assignmentCompleted.rawValue,
            ])
            let cursor = try XCTUnwrap(initialEvents.nextCursor)

            let downCommand = DaemonClusterDownCommand(store: controlStore, dispatch: .init(repository: .init(store: controlStore), links: links),
                authorization: nil, controlEnvironment: { _ in controlEnvironment })
            let downPreview = try await downCommand.run(.init(command: .down, manifestPath: path, dryRun: true, cluster: true,
                timeoutSeconds: 30, parallelism: 1, output: .json), text: manifest, subject: subject, caller: nil)
            struct DownPreview: Decodable { let clusterPlanSHA256: String; let operationUUID: UUID }
            let down = try JSONDecoder().decode(DownPreview.self, from: Data(downPreview.standardOutput.utf8))
            let stopped = try await downCommand.run(.init(command: .down, manifestPath: path, confirmationPlanSHA256: down.clusterPlanSHA256,
                dryRun: false, cluster: true, timeoutSeconds: 30, parallelism: 1, output: .json), text: manifest, subject: subject, caller: nil)
            XCTAssertEqual(stopped.exitCode, 0, stopped.standardOutput + stopped.standardError)
            let reopened = SQLiteStateStore(configuration: controlStore.configuration)
            let stoppedPage = try status(reopened)
            XCTAssertEqual(stoppedPage.operationUUID, down.operationUUID)
            XCTAssertEqual(stoppedPage.operationKind, "down")
            let stoppedReplica = try XCTUnwrap(stoppedPage.replicas.first { $0.nodeUUID == fixture.workerID })
            XCTAssertEqual(stoppedReplica.observationStatus, "observed")
            XCTAssertEqual(stoppedReplica.observation?.lifecycle, .stopped)
            XCTAssertEqual(stoppedReplica.observation?.resourceUUID, running.observation?.resourceUUID)
            let refused = try replicaLogs(store: reopened, project: preview.projectUUID, links: links, actor: actor,
                                          controlEnvironment: controlEnvironment, audit: controlReadAudit)
            XCTAssertNotEqual(refused.exitCode, 0)
            XCTAssertTrue(refused.standardError.contains("This replica has no verified current assignment."), refused.standardError)
            XCTAssertTrue(refused.standardOutput.isEmpty)
            try await DaemonClusterRemoteEvents(store: reopened, links: links).collect(link)
            let resumedEvents = try ClusterRemoteEventRepository(store: reopened).retainedPage(
                node: fixture.workerID, after: cursor, pageSize: 32
            )
            XCTAssertNil(resumedEvents.retentionGap)
            let downOperations = resumedEvents.events.filter { $0.clusterOperationUUID == down.operationUUID }
            XCTAssertEqual(downOperations.map(\.event.type), [
                ClusterEventKind.assignmentAccepted.rawValue, ClusterEventKind.assignmentCompleted.rawValue,
            ])
            XCTAssertTrue(Set(initialEvents.events.map(\.event.id)).isDisjoint(with: resumedEvents.events.map(\.event.id)))
            try requireClusterMetrics(control: reopened, worker: workerStore, node: fixture.workerID,
                                      linkOperation: session.clusterOperationUUID, assignments: [preview.operationUUID, down.operationUUID])
        }
    }
}
#endif
