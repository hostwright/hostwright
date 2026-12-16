#if HOSTWRIGHT_TEST_RUNTIME
import CryptoKit
import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightCommandTransport
import HostwrightControlPlane
import HostwrightRuntime
import HostwrightCore
import HostwrightManifest
import HostwrightObservability
import HostwrightPolicy
import HostwrightReconciler
import HostwrightScheduler
import HostwrightSecrets
import Synchronization
@testable import HostwrightDaemon
@testable import HostwrightState
import XCTest

final class DaemonClusterRecordedMixedUpTests: XCTestCase {
    func testConfirmedMixedUpReplaysAndReportsTheWorkerStoppedAfterDown() async throws {
        try await runMixedLifecycle(dependent: false)
    }

    func testConfirmedMixedUpKeepsBindMountOnControlAndReplaysExactly() async throws {
        try await runMixedLifecycle(dependent: false, removalMode: .explicit)
    }

    func testConfirmedMixedUpKeepsFileSecretsOnControlWithoutAWorkerGrant() async throws {
        try await runMixedLifecycle(dependent: false, fileSecret: true)
    }

    func testConfirmedClusterRemovalWaitsForVerifiedRemoteDependencyAbsence() async throws {
        try await runMixedLifecycle(dependent: true, removalMode: .explicit)
    }

    func testClusterCleanupBindsNodeTokensToOneConfirmationAndRecoversAfterReopen() async throws {
        try await runMixedLifecycle(dependent: true, removalMode: .cleanup)
    }

    func testClusterStopResumesLostReplyAndRetainsTheVerifiedReplicas() async throws {
        try await runMixedLifecycle(dependent: true, stopOnly: true)
    }

    func testWorkerStartAfterVerifiedStopReusesTheRetainedReplicaAcrossReplay() async throws {
        try await runMixedLifecycle(dependent: true, stopOnly: true, startWorker: true)
    }

    func testControlStartResumesTheConfirmedIntentAndKeepsRetainedOwnership() async throws {
        try await runMixedLifecycle(dependent: false, stopOnly: true, startControl: true)
    }

    func testClusterStartResumesAfterReopenAndSupportsAnotherStopAndStart() async throws {
        try await runMixedLifecycle(dependent: true, stopOnly: true, startCluster: true)
    }

    func testClusterRestartResumesBothPhasesUnderOneConfirmation() async throws {
        try await runMixedLifecycle(dependent: true, restartCluster: true)
    }

    func testWorkerScaleDownRevokesOnlyTheDepartingRecordedSecretBinding() async throws {
        try await runMixedLifecycle(dependent: false, scaleDown: true)
    }

    func testWorkerScaleDownRemovesOnlyDepartingIsolatedKeychainItems() async throws {
        let secrets = try IsolatedScaleDownSecrets()
        try await runMixedLifecycle(dependent: false, scaleDown: true, isolatedSecrets: secrets)
    }

    func testWorkerStopsTheSupersededRecordedInstanceAcrossLostReply() async throws {
        try await runMixedLifecycle(dependent: false, supersede: true)
    }

    private enum RemovalMode { case explicit, cleanup }

    private func runMixedLifecycle(
        dependent: Bool, removalMode: RemovalMode? = nil, stopOnly: Bool = false, startWorker: Bool = false,
        startControl: Bool = false, startCluster: Bool = false, restartCluster: Bool = false,
        fileSecret: Bool = false, scaleDown: Bool = false, supersede: Bool = false,
        isolatedSecrets: IsolatedScaleDownSecrets? = nil
    ) async throws {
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
            "--cluster-bind-address", "127.0.0.1", "--cluster-bind-port", "8443", "--cluster-allow-peer", "127.0.0.1/32"]
            + (scaleDown ? ["--cluster-secret-delivery"] : []))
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
            environment.secretResolver = { hostwrightDefaultSecretResolver(store: UnavailableKeychainSecretStore()) }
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
        let workerEnvironment = {
            var configured = environment(for: worker, store: workerStore, nodeID: fixture.workerID)
            if scaleDown {
                let authorization = DaemonClusterInitialUpAuthorization(store: workerStore,
                    rbac: RBACAuthorizationEngine(repository: workerStore.rbac),
                    admission: AdmissionPolicyEngine(repository: workerStore.admission))
                _ = HostwrightDaemonControlService.configureClusterControl(
                    role: .worker, secretDeliveryEnabled: true, store: workerStore, clusterKeychain: isolatedSecrets?.keychain,
                    links: DaemonClusterControlLinks(), authorization: authorization, environment: &configured
                )
            }
            return configured
        }()
        let workerPlanner = ClusterWorkerLifecyclePlanning(environment: workerEnvironment)
        let workerStatus = ClusterAssignedReadinessCollection(store: workerStore, runtime: workerEnvironment.runtimeAdapterForProvider,
                                                              allowRecordingInventory: true)
        let links = DaemonClusterControlLinks()
        let controlReadAudit = TamperEvidentAuditTrail(store: controlStore, keyStore: InMemoryAuditSigningKeyStore())
        let workerReadAudit = TamperEvidentAuditTrail(store: workerStore, keyStore: InMemoryAuditSigningKeyStore())
        let scaleAuthorization = DaemonClusterInitialUpAuthorization(store: controlStore,
            rbac: RBACAuthorizationEngine(repository: controlStore.rbac),
            admission: AdmissionPolicyEngine(repository: controlStore.admission))
        let secretValue = try HostwrightSecretValue("ephemeral-rehearsal-\(UUID())")
        let controlSecrets: (@Sendable () -> any HostwrightSecretResolving)? = if scaleDown {
            { RecordedFixtureSecretResolver(value: secretValue) }
        } else {
            nil
        }
        let controller = DaemonClusterLifecycleCommand(store: controlStore, links: links,
            authorization: scaleDown ? scaleAuthorization : nil, controlEnvironment: { _ in controlEnvironment },
            placementPressureProbe: probe, auditRecorder: scaleDown ? controlReadAudit : nil, secretResolver: controlSecrets)
        let scaleActor = LocalSubject(identifier: subject, userID: 501, codeIdentityHash: peer.codeDirectoryHash)
        func recordedLifecycle(
            _ command: LifecycleCommandKind = .up, path: String, text: String, confirmation: String? = nil
        ) async throws -> CLIRunResult {
            let pin = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
            let arguments = [command.rawValue, path, "--cluster", "--json", "--manifest-sha256", pin]
                + (confirmation.map { ["--confirm-plan", $0] } ?? ["--dry-run"])
            let project = HostwrightResourceUUID.legacy(kind: "project", identifier: "project-mixed-recording")
            let route = try CLIControlRoute.classify(arguments: arguments).withAuthorizationScope(
                .init(projectIdentifier: project, resourceIdentifier: nil)
            )
            guard case .lifecycle(let options) = try CLICommand.parse(arguments: arguments) else {
                throw ClusterAssignmentStateError.invalidBinding
            }
            let caller = ClusterLifecycleCaller(request: .init(requestID: UUID().uuidString.lowercased(),
                operation: route.operation, timeoutMilliseconds: 30_000, body: route.requestBody()), actor: scaleActor)
            return try await controller.run(options, text: text, subject: subject, caller: caller)
        }
        let controlResource: String
        if fileSecret {
            let secret = root.appendingPathComponent("control/local-secret").resolvingSymlinksInPath()
            XCTAssertTrue(FileManager.default.createFile(atPath: secret.path, contents: Data(UUID().uuidString.utf8),
                attributes: [.posixPermissions: 0o600]))
            controlResource = "    secretEnv: {TOKEN: 'local-file://\(secret.path)'}"
        } else {
            let bind = root.appendingPathComponent("control/data", isDirectory: true)
            try FileManager.default.createDirectory(at: bind, withIntermediateDirectories: false)
            controlResource = """
                    volumes:
                      - {type: bind, source: ./data, target: /data, readOnly: true}
                """
        }
        let dependency = dependent ? "\n    dependsOn: {web: started}" : ""
        let mixedManifest = stateless + "\n" + """
                scheduling:
                  requiredAffinity:
                    - {key: hostwright.io/node, operator: in, values: [measured-worker-0]}
                    - {key: pool, operator: in, values: [portable]}
              bound:
                image: \(reference)
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
            """ + "\n" + controlResource + dependency
        let workerOnly = scaleDown || supersede
        let manifest: String
        if scaleDown {
            manifest = stateless + "\n" + """
                    replicas: 2
                    secretEnv: {TOKEN: 'keychain://recorded-rehearsal/value'}
                    scheduling:
                      requiredAffinity:
                        - {key: hostwright.io/node, operator: in, values: [measured-worker-0]}
                """
        } else if supersede {
            manifest = stateless + "\n" + """
                    scheduling:
                      preferredAffinity:
                        - {key: hostwright.io/node, operator: in, values: [measured-worker-0], weight: 100}
                  queue:
                    image: \(reference)
                    volumes: ["state:/state"]
                    resources:
                      requests: {cpus: 1, memory: 256MiB}
                      limits: {cpus: 1, memory: 256MiB}
                    scheduling:
                      requiredAffinity:
                        - {key: hostwright.io/node, operator: in, values: [measured-worker-0]}
                volumes:
                  state: {capacity: 2MiB}
                """
        } else {
            manifest = mixedManifest
        }
        let retirement = ClusterWorkerSupersededStop(store: workerStore, environment: workerEnvironment)
        enum LostWorkerReceipt: Error { case interrupted }
        let loseWorkerReceipt = Mutex(true)
        let changeLeafOnDispatch = Mutex<ClusterWorkerPlanSliceRequest.Command?>(nil)
        let lifecycleDispatches = Mutex<[String: Int]>([:])
        let replacementLeaf = String(repeating: "9", count: 64)
        let setWorkerLeaf: @Sendable (String) throws -> Void = { leaf in
            try controlStore.withValidatedConnection {
                try $0.run("UPDATE cluster_nodes SET server_certificate_sha256 = ? WHERE node_uuid = ?",
                           bindings: [.text(leaf), .text(fixture.workerID.uuidString.lowercased())])
            }
        }
        let lifecycleAudit = ClusterReadAuditHook(trail: controlReadAudit) { event in
            if changeLeafOnDispatch.withLock({ armed in
                guard let command = armed, event.reasonCode == "cluster.assignment.\(command.rawValue).issued" else { return false }
                armed = nil
                return true
            }) {
                try setWorkerLeaf(replacementLeaf)
            }
        }
        let loseStartReceipt = Mutex(true)
        @Sendable func workerOptions(_ request: ClusterWorkerPlanSliceRequest, confirmation: String?) -> LifecycleCLIOptions {
            let command: LifecycleCommandKind = switch request.command {
            case .down: .down
            case .stop: .stop
            case .start: .start
            case .remove: .rm
            default: .up
            }
            return .init(command: command, stateDatabasePath: workerStore.path, confirmationPlanSHA256: confirmation,
                dryRun: confirmation == nil, timeoutSeconds: request.timeoutSeconds, parallelism: request.parallelism)
        }
        let stageSecrets: ClusterEnrolledHeartbeat.SecretStageHandler?
        let authorizeSecretInstall: ClusterEnrolledHeartbeat.SecretInstallAuthorizer?
        if scaleDown {
            let storage = try XCTUnwrap(workerEnvironment.clusterWorkerSecretStorage)
            let executor = DaemonWorkerLifecycleExecution(store: workerStore, environment: workerEnvironment)
            let installer = ClusterWorkerSecretInstallation(store: workerStore, storage: storage)
            stageSecrets = { request, confirmation, _, requireLive in
                try executor.stageSecrets(request, confirmation: confirmation,
                    options: workerOptions(request, confirmation: confirmation), authority: workerAuthority,
                    requireLiveSession: requireLive)
            }
            authorizeSecretInstall = { request, _, requireLive in
                let install = try await installer.authorize(request, authority: workerAuthority, requireLiveSession: requireLive)
                return { value in
                    guard value.utf8Data == secretValue.utf8Data else { throw ClusterSecretBindingError.valueConflict }
                    try await install(value)
                }
            }
        } else {
            stageSecrets = nil
            authorizeSecretInstall = nil
        }
        struct ScalePreview: Decodable { let clusterPlanSHA256: String }
        struct Preview: Decodable {
            let clusterPlanSHA256: String
            let operationUUID: UUID
            let projectUUID: UUID
            let placement: ClusterPlacementMap
        }
        let recordObservability = removalMode == nil && !stopOnly && !restartCluster && !fileSecret && !workerOnly
        try await fixture.withTransport(workerStore: workerStore, recordLinkEvents: recordObservability, planSlice: { request, handoff in
            XCTAssertEqual(handoff.nodeID, ClusterNodeID(uuid: authority.controlNodeUUID))
            do {
                let options = workerOptions(request, confirmation: nil)
                let offer = try XCTUnwrap(request.offer)
                if let stop = request.supersededStop {
                    return try await retirement.preview(offer, operation: request.operationUUID, predecessor: stop.predecessor,
                        previousOperation: stop.previousOperationUUID, timeoutSeconds: request.timeoutSeconds,
                        authority: workerAuthority, retiresLocalPlacements: stop.retiresLocalPlacements == true).planSHA256
                }
                if let down = request.down {
                    return try workerPlanner.previewDown(options: options, offer: offer, operationUUID: request.operationUUID,
                        assignmentGenerations: request.assignmentGenerations, predecessor: down.predecessor,
                        previousOperation: down.previousOperationUUID, scheduleSHA256: down.scheduleSHA256, authority: workerAuthority).planSHA256
                }
                if let start = request.start {
                    return try workerPlanner.previewStart(options: options, offer: offer, operationUUID: request.operationUUID,
                        assignmentGenerations: request.assignmentGenerations, start: start, authority: workerAuthority).planSHA256
                }
                if let remove = request.removal {
                    return try workerPlanner.previewRemoval(options: options, offer: offer, operationUUID: request.operationUUID,
                        assignmentGenerations: request.assignmentGenerations, down: remove.predecessor,
                        downOperation: remove.previousOperationUUID, authority: workerAuthority, cleanup: remove.cleanup == true).planSHA256
                }
                return try workerPlanner.preview(options: options, offer: offer, operationUUID: request.operationUUID,
                    assignmentGenerations: request.assignmentGenerations, authority: workerAuthority).planSHA256
            } catch {
                XCTFail("Worker preview failed: \(error)")
                throw error
            }
        }, executeSlice: { request, confirmation, _, requireLiveSession in
            lifecycleDispatches.withLock { $0[request.command.rawValue, default: 0] += 1 }
            do {
                let options = workerOptions(request, confirmation: confirmation)
                let offer = try XCTUnwrap(request.offer)
                let result: LifecycleSagaExecutionResult
                if let stop = request.supersededStop {
                    result = try await retirement.execute(offer, operation: request.operationUUID, predecessor: stop.predecessor,
                        previousOperation: stop.previousOperationUUID, timeoutSeconds: request.timeoutSeconds,
                        confirmation: confirmation, authority: workerAuthority,
                        retiresLocalPlacements: stop.retiresLocalPlacements == true, requireLiveSession: requireLiveSession)
                    if result.status == .succeeded, loseWorkerReceipt.withLock({ pending in defer { pending = false }; return pending }) {
                        throw LostWorkerReceipt.interrupted
                    }
                } else if let down = request.down {
                    result = try await workerPlanner.executeDownOffer(options: options, offer: offer, operationUUID: request.operationUUID,
                        assignmentGenerations: request.assignmentGenerations, previousOperation: down.previousOperationUUID,
                        scheduleSHA256: down.scheduleSHA256, wave: .init(predecessor: down.predecessor, index: XCTUnwrap(down.wave)),
                        authority: workerAuthority, requireLiveSession: requireLiveSession)
                    if request.command == .stop, result.status == .succeeded,
                       loseWorkerReceipt.withLock({ pending in defer { pending = false }; return pending }) {
                        if dependent {
                            let dependentActions = try await control.runtime.recordedActions().map(\.kind)
                            XCTAssertEqual(dependentActions, ["create", "start", "stop"])
                        }
                        throw LostWorkerReceipt.interrupted
                    }
                } else if let start = request.start {
                    result = try await workerPlanner.executeStart(options: options, offer: offer, operationUUID: request.operationUUID,
                        assignmentGenerations: request.assignmentGenerations, start: start, authority: workerAuthority,
                        requireLiveSession: requireLiveSession)
                    if result.status == .succeeded, loseStartReceipt.withLock({ pending in defer { pending = false }; return pending }) {
                        throw LostWorkerReceipt.interrupted
                    }
                } else if let remove = request.removal {
                    result = try await workerPlanner.executeRemoval(options: options, offer: offer, operationUUID: request.operationUUID,
                        assignmentGenerations: request.assignmentGenerations, down: remove.predecessor,
                        downOperation: remove.previousOperationUUID, authority: workerAuthority, cleanup: remove.cleanup == true, requireLiveSession: requireLiveSession)
                    if result.status == .succeeded, loseWorkerReceipt.withLock({ pending in defer { pending = false }; return pending }) {
                        if dependent {
                            let prerequisite = try await control.runtime.recordedActions().map(\.kind)
                            XCTAssertEqual(prerequisite, ["create", "start", "stop", "remove"])
                        }
                        throw LostWorkerReceipt.interrupted
                    }
                } else {
                    result = try await workerPlanner.executeOffer(options: options, offer: offer, operationUUID: request.operationUUID,
                        assignmentGenerations: request.assignmentGenerations, authority: workerAuthority, requireLiveSession: requireLiveSession)
                }
                return try DaemonWorkerLifecycleExecution.sliceResult(result, operation: request.operationUUID, store: workerStore)
            } catch LostWorkerReceipt.interrupted {
                throw LostWorkerReceipt.interrupted
            } catch {
                XCTFail("Worker execution failed: \(error)")
                throw error
            }
        }, deliverReadiness: { request, _ in
            try ClusterAssignedReadinessDelivery(store: workerStore).receive(request.facts, binding: request.binding,
                operationUUID: request.operationUUID, authority: workerAuthority)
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
        }, pressureProbe: probe, stageSecrets: stageSecrets, authorizeSecretInstall: authorizeSecretInstall,
            workerExecutionAudit: workerOnly ? workerReadAudit : nil) { session, timeout, _, _ in
            let link = DaemonClusterControlLinks.Link(target: .init(nodeUUID: fixture.workerID, address: "127.0.0.1:4431",
                serverSHA256: session.worker.certificateSHA256), authority: authority, session: session,
                events: recordObservability ? controlStore.events : nil)
            let roster = ClusterNodeRepository(store: controlStore)
            let sampleStart = ContinuousClock.now
            _ = try await DaemonClusterHeartbeats.registerMeasuredLink(link, repository: .init(store: controlStore),
                roster: roster, links: links, events: controlStore.events, timeout: timeout, sampleAt: sampleStart)
            defer { links.discard(link) }
            if scaleDown {
                try ClusterSecretPolicyRepository(store: controlStore).set(
                    allowed: true, scope: .init(nodeUUID: fixture.workerID, projectUUID: nil)
                )
            }
            if recordObservability {
                _ = try await DaemonClusterHeartbeats.receiveHeartbeat(link, roster: roster, links: links, events: controlStore.events,
                    timeout: timeout, sampleAt: sampleStart.advanced(by: .seconds(60)))
            }
            let path = control.configuration.configPath
            let dryRun = if scaleDown {
                try await recordedLifecycle(path: path, text: manifest)
            } else {
                try await controller.run(.init(command: .up, manifestPath: path, dryRun: true, cluster: true, output: .json),
                    text: manifest, subject: subject)
            }
            let preview = try JSONDecoder().decode(Preview.self, from: Data(dryRun.standardOutput.utf8))
            if workerOnly {
                XCTAssertEqual(preview.placement.replicas.map { $0.replicaIndex }, scaleDown ? [0, 1] : [0, 0])
                XCTAssertEqual(Set(preview.placement.replicas.map { $0.nodeUUID }), [fixture.workerID])
            } else {
                XCTAssertEqual(Dictionary(uniqueKeysWithValues: preview.placement.replicas.map { ($0.serviceName, $0.nodeUUID) }),
                    ["bound": authority.controlNodeUUID, "web": fixture.workerID])
            }
            let confirm = LifecycleCLIOptions(command: .up, manifestPath: path, confirmationPlanSHA256: preview.clusterPlanSHA256,
                dryRun: false, cluster: true, output: .json)
            let result = if scaleDown {
                try await recordedLifecycle(path: path, text: manifest, confirmation: preview.clusterPlanSHA256)
            } else {
                try await controller.run(confirm, text: manifest, subject: subject)
            }
            guard result.exitCode == 0 else {
                let localGroups = try controlStore.operationGroups.loadAll()
                let remoteGroups = try workerStore.operationGroups.loadAll()
                let checkpoints = (localGroups + remoteGroups).map { "\($0.plannedActionType):\($0.checkpoint)" }
                XCTFail(result.standardOutput + result.standardError + " checkpoints=\(checkpoints)")
                throw ClusterAssignmentStateError.staleAssignment
            }
            let journal = try XCTUnwrap(ClusterInitialUpJournal(store: controlStore).load(project: preview.projectUUID))
            XCTAssertEqual(journal.operationUUID, preview.operationUUID)
            let expectedOutcomes: [UUID: ClusterInitialUpJournal.Outcome.Status] = workerOnly
                ? [fixture.workerID: .executed]
                : [authority.controlNodeUUID: .executed, fixture.workerID: .executed]
            XCTAssertEqual(journal.outcomes.mapValues(\.status), expectedOutcomes)
            let replay = if scaleDown {
                try await recordedLifecycle(path: path, text: manifest, confirmation: preview.clusterPlanSHA256)
            } else {
                try await controller.run(confirm, text: manifest, subject: subject)
            }
            XCTAssertEqual(replay.exitCode, 0, replay.standardError)
            let local = try await control.runtime.recordedActions()
            let remote = try await worker.runtime.recordedActions()
            if supersede {
                XCTAssertTrue(local.isEmpty)
                let first = try XCTUnwrap(preview.placement.replicas.first { $0.serviceName == "queue" })
                let moved = try XCTUnwrap(preview.placement.replicas.first { $0.serviceName == "web" })
                let destination = ClusterReplicaPlacement(serviceName: moved.serviceName, replicaIndex: moved.replicaIndex,
                    nodeUUID: authority.controlNodeUUID, epoch: moved.epoch + 1)
                let newMap = ClusterPlacementMap(projectUUID: preview.projectUUID, replicas: [first, destination])
                let input = try ClusterAssignmentRecoveryInputs(canonicalManifest: journal.inputs.canonicalManifest,
                    canonicalPlacementMapJSON: String(decoding: ControlPlaneCanonicalJSON.encode(newMap), as: UTF8.self))
                let predecessor = try XCTUnwrap(journal.assignments[fixture.workerID])
                let next = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: preview.projectUUID,
                    generation: predecessor.generation + 1, fencingToken: UUID(), inputs: input)
                let operation = UUID()
                let request = try ClusterWorkerPlanSliceRequest(targetNodeUUID: fixture.workerID, operationUUID: operation,
                    offer: next, command: .stop, timeoutSeconds: 20, parallelism: 1,
                    assignmentGenerations: [fixture.workerID: next.generation],
                    supersededStop: .init(predecessor: predecessor, previousOperationUUID: preview.operationUUID))
                let hash = try await session.planSlice(request, timeout: timeout)
                let before = try await worker.runtime.inventory()
                let retainedID = first.placementID(projectUUID: preview.projectUUID)
                let stoppedID = moved.placementID(projectUUID: preview.projectUUID)
                let retained = try XCTUnwrap(before.containers.first { $0.ownership?.resourceUUID == retainedID })
                let original = try XCTUnwrap(before.containers.first { $0.ownership?.resourceUUID == stoppedID })
                XCTAssertEqual(retained.mounts.map { $0.target }, ["/state"])
                do {
                    _ = try await session.executeSlice(request, confirmation: hash, timeout: timeout,
                        recorder: controlReadAudit, subject: subject)
                    XCTFail("The first stop reply was not dropped.")
                } catch {}
                let receipt = try await session.executeSlice(request, confirmation: hash, timeout: timeout,
                    recorder: controlReadAudit, subject: subject)
                XCTAssertEqual(receipt.status, .alreadySucceeded)
                let after = try await worker.runtime.inventory()
                XCTAssertEqual(after.containers.first { $0.ownership?.resourceUUID == retainedID }, retained)
                let stopped = try XCTUnwrap(after.containers.first { $0.ownership?.resourceUUID == stoppedID })
                XCTAssertEqual(stopped.runtimeID, original.runtimeID)
                XCTAssertEqual(stopped.lifecycle, .stopped)
                XCTAssertEqual(stopped.ownership?.fencingToken, next.fencingToken.uuidString.lowercased())
                let actions = try await worker.runtime.recordedActions()
                XCTAssertEqual(actions.dropFirst(remote.count).map { $0.kind }, ["stop"])
                return
            }
            if scaleDown {
                XCTAssertTrue(local.isEmpty)
                let before = try await worker.runtime.inventory()
                XCTAssertEqual(before.containers.count, 2)
                let retainedID = preview.placement.replicas[0].placementID(projectUUID: preview.projectUUID)
                let retained = try XCTUnwrap(before.containers.first { $0.ownership?.resourceUUID == retainedID })
                let departedID = preview.placement.replicas[1].placementID(projectUUID: preview.projectUUID)
                func phase(_ workload: String) throws -> String? {
                    try workerStore.withValidatedConnection(readOnly: true) {
                        try $0.query("SELECT phase FROM cluster_secret_bindings WHERE workload_uuid = ?", bindings: [.text(workload)])
                            .first?.first ?? nil
                    }
                }
                XCTAssertEqual(try phase(retainedID), "installed")
                XCTAssertEqual(try phase(departedID), "installed")
                func activeResources() throws -> [String] {
                    try workerStore.schedulerAdmissions.activeReservations().compactMap { $0.runtimeOwnership?.resourceUUID }.sorted()
                }
                XCTAssertEqual(try activeResources(), [retainedID, departedID].sorted())
                let activated = try XCTUnwrap(journal.assignments[fixture.workerID])
                let scan = ScaleDownSecretScan(value: secretValue)
                let observed = try await worker.runtime.observe(desiredState: .init(projectName: "mixed-recording", services: []))
                XCTAssertEqual(observed.services.count, 2)
                for replica in preview.placement.replicas {
                    let placementID = try XCTUnwrap(UUID(uuidString: replica.placementID(projectUUID: preview.projectUUID)))
                    let target = try ClusterDependencyTarget(
                        projectUUID: preview.projectUUID, nodeUUID: fixture.workerID, placementID: placementID,
                        placementEpoch: replica.epoch, assignmentGeneration: activated.generation
                    )
                    let logs = try await workerStatus.replicaLogs(
                        target, binding: activated, operationUUID: preview.operationUUID, lineLimit: 20,
                        authority: workerAuthority, authorize: {}
                    )
                    XCTAssertEqual(logs, .exactRedactionUnavailable)
                    // Check the local recorder without exposing a secret-bearing workload through remote logs.
                    let service = try XCTUnwrap(observed.services.first {
                        $0.ownership?.resourceUUID == placementID.uuidString.lowercased()
                    })
                    let localLogs = try await worker.runtime.logs(for: service, tail: 20)
                    scan.check(Data(localLogs.text.utf8))
                }
                try scan.checkStores([controlStore, workerStore])
                let items = try isolatedSecrets?.installedItems(
                    in: workerStore, retained: retainedID, departing: departedID, expected: secretValue
                )
                let reduced = manifest.replacingOccurrences(of: "replicas: 2", with: "replicas: 1")
                let planned = try await recordedLifecycle(path: path, text: reduced)
                XCTAssertEqual(planned.exitCode, 0, planned.standardError + planned.standardOutput)
                let scale = try JSONDecoder().decode(ScalePreview.self, from: Data(planned.standardOutput.utf8))
                let lost = try await recordedLifecycle(path: path, text: reduced, confirmation: scale.clusterPlanSHA256)
                XCTAssertNotEqual(lost.exitCode, 0)
                let retry = try await recordedLifecycle(path: path, text: reduced, confirmation: scale.clusterPlanSHA256)
                XCTAssertEqual(retry.exitCode, 0, retry.standardError + retry.standardOutput)
                let active = try XCTUnwrap(ClusterInitialUpJournal(store: controlStore).load(project: preview.projectUUID))
                let placement = try ClusterSupersededStopPlan.placementMap(active.inputs, project: preview.projectUUID)
                XCTAssertEqual(placement.replicas, [preview.placement.replicas[0]])
                let after = try await worker.runtime.inventory()
                XCTAssertEqual(after.containers, [retained])
                XCTAssertEqual(try phase(retainedID), "installed")
                XCTAssertEqual(try phase(departedID), "revoked")
                XCTAssertEqual(try activeResources(), [retainedID])
                if let items {
                    try items.requireRetainedValue(secretValue)
                    try items.requireDepartedAbsent()
                }
                let actions = try await worker.runtime.recordedActions()
                XCTAssertEqual(actions.dropFirst(remote.count).map { $0.kind }, ["stop", "remove"])
                for command: LifecycleCommandKind in [.down, .rm] {
                    let cleanup = try await recordedLifecycle(command, path: path, text: reduced)
                    XCTAssertEqual(cleanup.exitCode, 0, cleanup.standardError + cleanup.standardOutput)
                    let plan = try JSONDecoder().decode(ScalePreview.self, from: Data(cleanup.standardOutput.utf8))
                    let completed = try await recordedLifecycle(command, path: path, text: reduced, confirmation: plan.clusterPlanSHA256)
                    XCTAssertEqual(completed.exitCode, 0, completed.standardError + completed.standardOutput)
                }
                let cleaned = try await worker.runtime.inventory()
                XCTAssertTrue(cleaned.containers.isEmpty)
                XCTAssertEqual(try phase(retainedID), "revoked")
                XCTAssertTrue(try activeResources().isEmpty)
                try items?.requireBothAbsent()
                try scan.checkStores([controlStore, workerStore])
                return
            }
            XCTAssertEqual(local.map { $0.service }, ["bound", "bound"])
            XCTAssertEqual(remote.map(\.service), ["web", "web"])
            XCTAssertEqual(local.map(\.kind), ["create", "start"])
            XCTAssertEqual(remote.map(\.kind), ["create", "start"])
            if fileSecret { return }

            let workerID = fixture.workerID
            if removalMode != nil {
                let upBinding = try XCTUnwrap(journal.assignments[workerID])
                func successor() throws -> ClusterAssignmentOffer {
                    try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: preview.projectUUID,
                        generation: upBinding.generation + 1, fencingToken: UUID(), inputs: journal.inputs)
                }
                let rejectedRemoval = try successor()
                XCTAssertThrowsError(try workerPlanner.previewRemoval(
                    options: .init(command: .rm, stateDatabasePath: workerStore.path, dryRun: true),
                    offer: rejectedRemoval, operationUUID: UUID(), assignmentGenerations: [workerID: rejectedRemoval.generation],
                    down: upBinding, downOperation: preview.operationUUID, authority: workerAuthority
                )) { XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment) }
            }

            let statusActor = LocalSubject(identifier: subject, userID: 501, codeIdentityHash: peer.codeDirectoryHash)
            let runningPage = try status(store: controlStore, project: preview.projectUUID, links: links,
                                         actor: statusActor, controlEnvironment: controlEnvironment)
            XCTAssertEqual(runningPage.operationUUID, preview.operationUUID)
            let running = try XCTUnwrap(runningPage.replicas.first { $0.nodeUUID == fixture.workerID })
            XCTAssertEqual(running.observationStatus, "observed")
            XCTAssertEqual(running.observation?.lifecycle, .running)
            func workerLogs(store: SQLiteStateStore) throws -> CLIRunResult {
                try replicaLogs(store: store, project: preview.projectUUID, links: links, actor: statusActor,
                                controlEnvironment: controlEnvironment, audit: controlReadAudit)
            }
            let initialEvents: HostwrightEventStreamPage?
            if recordObservability {
                try requireWorkerLog(try workerLogs(store: controlStore), node: workerID, operation: preview.operationUUID)
                initialEvents = try await collectAssignmentEvents(store: controlStore, links: links, link: link,
                    operation: preview.operationUUID)
            } else {
                initialEvents = nil
            }

            let schedule = try ClusterReplicaActionGraph(manifest: ManifestValidator.validated(journal.inputs.canonicalManifest),
                placements: preview.placement, controlNodeUUID: authority.controlNodeUUID).downReplicaSchedule()
            if restartCluster {
                try await verifyRestart(project: preview.projectUUID, manifest: manifest, path: path, subject: subject,
                    actor: .init(identifier: subject, userID: 501, codeIdentityHash: peer.codeDirectoryHash), store: controlStore,
                    links: links, environment: controlEnvironment, control: control, worker: worker)
                return
            }
            if stopOnly {
                let actor = LocalSubject(identifier: subject, userID: 501, codeIdentityHash: peer.codeDirectoryHash)
                func stop(_ command: DaemonClusterLifecycleCommand, confirmation: String?, actor: LocalSubject) async throws -> CLIRunResult {
                    let arguments = ["stop", path, "--cluster", "--timeout", "30", "--parallelism", "1", "--output", "json"]
                        + (confirmation.map { ["--confirm-plan", $0] } ?? ["--dry-run"])
                    let route = try CLIControlRoute.classify(arguments: arguments)
                        .withAuthorizationScope(.init(projectIdentifier: preview.projectUUID.uuidString.lowercased(), resourceIdentifier: nil))
                    let caller = ClusterLifecycleCaller(request: .init(requestID: UUID().uuidString.lowercased(), operation: route.operation,
                        timeoutMilliseconds: 30_000, body: route.requestBody()), actor: actor)
                    guard case .lifecycle(let options) = try CLICommand.parse(arguments: arguments) else {
                        throw ClusterAssignmentStateError.invalidBinding
                    }
                    return try await command.run(options, text: manifest, subject: subject, caller: caller)
                }
                func stopController() -> DaemonClusterLifecycleCommand {
                    let authorization = DaemonClusterInitialUpAuthorization(store: controlStore, rbac: .init(repository: controlStore.rbac),
                        admission: .init(repository: controlStore.admission))
                    return DaemonClusterLifecycleCommand(store: controlStore, links: links, authorization: authorization,
                        controlEnvironment: { _ in controlEnvironment }, auditRecorder: lifecycleAudit)
                }
                let command = stopController()
                let planned = try await stop(command, confirmation: nil, actor: actor)
                XCTAssertEqual(planned.exitCode, 0, planned.standardOutput + planned.standardError)
                struct StopPreview: Decodable {
                    let clusterPlanSHA256: String
                    let operationUUID: UUID
                }
                let commitment = try JSONDecoder().decode(StopPreview.self, from: Data(planned.standardOutput.utf8))
                do {
                    let foreign = LocalSubject(identifier: subject, userID: 502, codeIdentityHash: peer.codeDirectoryHash)
                    _ = try await stop(command, confirmation: commitment.clusterPlanSHA256, actor: foreign)
                    XCTFail("The changed operator identity must not stop workloads.")
                } catch {
                    XCTAssertEqual((error as? HostwrightDiagnostic)?.code, .daemonDenied)
                }
                let controlBeforeStop = try await control.runtime.recordedActions()
                let workerBeforeStop = try await worker.runtime.recordedActions()
                XCTAssertEqual(controlBeforeStop, local)
                XCTAssertEqual(workerBeforeStop, remote)
                if !startWorker && !startControl && !startCluster {
                    changeLeafOnDispatch.withLock { $0 = .stop }
                    let stale = try await stop(command, confirmation: commitment.clusterPlanSHA256, actor: actor)
                    XCTAssertEqual(stale.exitCode, CLIExitCode.partialFailure.rawValue)
                    XCTAssertNil(changeLeafOnDispatch.withLock { $0 })
                    XCTAssertTrue(links.areCurrent([link]))
                    XCTAssertEqual(lifecycleDispatches.withLock { $0["stop", default: 0] }, 0)
                    try setWorkerLeaf(session.worker.certificateSHA256)
                }
                let interrupted = try await stop(command, confirmation: commitment.clusterPlanSHA256, actor: actor)
                XCTAssertEqual(interrupted.exitCode, CLIExitCode.partialFailure.rawValue, interrupted.standardOutput + interrupted.standardError)
                XCTAssertFalse(loseWorkerReceipt.withLock { $0 })
                func setOperatorGeneration(_ generation: Int) throws {
                    try controlStore.withValidatedConnection {
                        try $0.run("UPDATE peer_identities SET generation = ? WHERE subject_id = ?",
                                   bindings: [.int(generation), .text(subject)])
                    }
                }
                try setOperatorGeneration(2)
                do {
                    _ = try await stop(stopController(), confirmation: commitment.clusterPlanSHA256, actor: actor)
                    XCTFail("A new operator generation must not consume the previous Stop approval.")
                } catch {
                    XCTAssertEqual(error as? ClusterPlanCommitmentError, .confirmationMismatch)
                }
                try setOperatorGeneration(1)
                let resumed = try await stop(stopController(), confirmation: commitment.clusterPlanSHA256, actor: actor)
                XCTAssertEqual(resumed.exitCode, 0, resumed.standardOutput + resumed.standardError)
                let reopened = ClusterInitialUpJournal(store: SQLiteStateStore(configuration: controlStore.configuration))
                let status = try XCTUnwrap(reopened.projectStatus(project: preview.projectUUID, authority: authority))
                XCTAssertEqual(status.operationKind, "stop")
                XCTAssertEqual(status.operation, commitment.operationUUID)
                XCTAssertEqual(status.nodes.mapValues(\.outcome), [authority.controlNodeUUID: .executed, workerID: .executed])
                XCTAssertNil(try reopened.loadTeardown(project: preview.projectUUID, schedule: schedule, authority: authority))
                let stopped = try XCTUnwrap(reopened.loadTeardown(project: preview.projectUUID, schedule: schedule, authority: authority, kind: .stop))
                XCTAssertEqual(stopped.nextWave, schedule.waves.count)
                let controlActions = try await control.runtime.recordedActions().map(\.kind)
                let workerActions = try await worker.runtime.recordedActions().map(\.kind)
                XCTAssertEqual(controlActions, ["create", "start", "stop"])
                XCTAssertEqual(workerActions, ["create", "start", "stop"])
                let workerCompletions = try workerStore.events.loadAll().filter {
                    $0.type == ClusterEventKind.assignmentCompleted.rawValue &&
                        ClusterEventPayload.decode($0)?.clusterOperationUUID == commitment.operationUUID
                }
                XCTAssertEqual(workerCompletions.count, 1)
                XCTAssertEqual(try controlStore.ownership.clusterContainers(projectUUID: preview.projectUUID, nodeUUID: authority.controlNodeUUID).count, 1)
                let workerOwners = try workerStore.ownership.clusterContainers(projectUUID: preview.projectUUID, nodeUUID: workerID)
                XCTAssertEqual(workerOwners.count, 1)
                if startCluster {
                    func start(_ controller: DaemonClusterLifecycleCommand, confirmation: String?) async throws -> CLIRunResult {
                        let arguments = ["start", path, "--cluster", "--timeout", "30", "--parallelism", "1", "--json"]
                            + (confirmation.map { ["--confirm-plan", $0] } ?? ["--dry-run"])
                        let route = try CLIControlRoute.classify(arguments: arguments)
                            .withAuthorizationScope(.init(projectIdentifier: preview.projectUUID.uuidString.lowercased(), resourceIdentifier: nil))
                        XCTAssertEqual(route.mutating, confirmation != nil)
                        let caller = ClusterLifecycleCaller(request: .init(requestID: UUID().uuidString.lowercased(), operation: route.operation,
                            timeoutMilliseconds: 30_000, body: route.requestBody()), actor: actor)
                        var environment = controlEnvironment.authorizingClusterLifecycle(as: subject, caller: caller)
                        environment.readBoundedTextFile = { requested, maximumBytes in
                            try XCTUnwrap(requested == path && manifest.utf8.count <= maximumBytes ? manifest : nil)
                        }
                        environment.runClusterLifecycle = { options, text, _, caller in
                            try await controller.run(options, text: text, subject: subject, caller: caller)
                        }
                        return HostwrightCLI.run(arguments: arguments, environment: environment)
                    }
                    let controller = stopController()
                    let draft = try await start(controller, confirmation: nil)
                    guard draft.exitCode == 0 else { XCTFail(draft.standardError); return }
                    let approved = try JSONDecoder().decode(StopPreview.self, from: Data(draft.standardOutput.utf8))
                    let invalid = try await start(controller, confirmation: String(repeating: "f", count: 64))
                    XCTAssertEqual(invalid.exitCode, CLIExitCode.confirmationMismatch.rawValue)
                    let before = try await worker.runtime.recordedActions().map(\.kind)
                    XCTAssertEqual(before, workerActions)
                    changeLeafOnDispatch.withLock { $0 = .start }
                    let stale = try await start(controller, confirmation: approved.clusterPlanSHA256)
                    XCTAssertEqual(stale.exitCode, CLIExitCode.partialFailure.rawValue)
                    XCTAssertNil(changeLeafOnDispatch.withLock { $0 })
                    XCTAssertTrue(links.areCurrent([link]))
                    XCTAssertEqual(lifecycleDispatches.withLock { $0["start", default: 0] }, 0)
                    try setWorkerLeaf(session.worker.certificateSHA256)
                    let partial = try await start(controller, confirmation: approved.clusterPlanSHA256)
                    XCTAssertEqual(partial.exitCode, CLIExitCode.partialFailure.rawValue, partial.standardOutput + partial.standardError)
                    XCTAssertFalse(loseStartReceipt.withLock { $0 })
                    let partialStatus = try XCTUnwrap(reopened.projectStatus(project: preview.projectUUID, authority: authority))
                    XCTAssertEqual(partialStatus.nodes[workerID]?.outcome, .pending)
                    let resumed = try await start(stopController(), confirmation: approved.clusterPlanSHA256)
                    XCTAssertEqual(resumed.exitCode, 0, resumed.standardOutput + resumed.standardError)
                    let finalStatus = try XCTUnwrap(reopened.projectStatus(project: preview.projectUUID, authority: authority))
                    XCTAssertEqual(finalStatus.operationKind, "start")
                    XCTAssertEqual(finalStatus.operation, approved.operationUUID)
                    try requireWorkerLog(try workerLogs(store: controlStore), node: workerID, operation: approved.operationUUID)
                    XCTAssertEqual(finalStatus.nodes.mapValues(\.outcome), [authority.controlNodeUUID: .executed, workerID: .executed])
                    func currentTarget(_ node: UUID) throws -> ClusterDependencyTarget {
                        let placement = try XCTUnwrap(schedule.waves.joined().first { $0.nodeUUID == node })
                        let binding = try XCTUnwrap(finalStatus.nodes[node]?.binding)
                        return try .init(projectUUID: preview.projectUUID, nodeUUID: node, placementID: placement.placementID,
                            placementEpoch: placement.epoch, assignmentGeneration: binding.generation)
                    }
                    let controlTarget = try currentTarget(authority.controlNodeUUID)
                    let collector = ClusterAssignedReadinessCollection(store: controlStore,
                        runtime: controlEnvironment.runtimeAdapterForProvider, allowRecordingInventory: true)
                    let local = try await collector.observeControlReplicas([controlTarget], expected: finalStatus, authority: authority, authorize: {})
                    let workerBinding = try XCTUnwrap(finalStatus.nodes[workerID]?.binding)
                    let remote = try await session.observeReplicas(.init(targetNodeUUID: workerID, operationUUID: finalStatus.operation,
                        binding: workerBinding, targets: [currentTarget(workerID)]), timeout: timeout, authorize: {})
                    XCTAssertEqual(local.first?.observation?.lifecycle, .running)
                    XCTAssertEqual(remote.first?.observation?.lifecycle, .running)
                    let tail = try await collector.controlReplicaLogs(controlTarget, expected: finalStatus, lineLimit: 10,
                        authority: authority, authorize: {})
                    guard case .tail(let latest) = tail else { XCTFail("Expected a tail for the current control replica."); return }
                    XCTAssertTrue(latest.text.contains("start"))
                    do {
                        _ = try await stop(stopController(), confirmation: commitment.clusterPlanSHA256, actor: actor)
                        XCTFail("An older Stop confirmation must not report success after Start.")
                    } catch ClusterPlanCommitmentError.confirmationMismatch {}
                    let replayed = try await start(stopController(), confirmation: approved.clusterPlanSHA256)
                    XCTAssertEqual(replayed.exitCode, 0, replayed.standardOutput + replayed.standardError)

                    let secondStopController = stopController()
                    let nextStopPreview = try await stop(secondStopController, confirmation: nil, actor: actor)
                    let nextStop = try JSONDecoder().decode(StopPreview.self, from: Data(nextStopPreview.standardOutput.utf8))
                    XCTAssertNotEqual(nextStop.clusterPlanSHA256, commitment.clusterPlanSHA256)
                    let secondStop = try await stop(secondStopController, confirmation: nextStop.clusterPlanSHA256, actor: actor)
                    guard secondStop.exitCode == 0 else {
                        let local = try await control.runtime.recordedActions().map(\.kind)
                        let remote = try await worker.runtime.recordedActions().map(\.kind)
                        XCTFail(secondStop.standardOutput + secondStop.standardError + " control=\(local) worker=\(remote)")
                        return
                    }
                    let stoppedAgain = try XCTUnwrap(reopened.projectStatus(project: preview.projectUUID, authority: authority))
                    XCTAssertEqual(stoppedAgain.operationKind, "stop")
                    XCTAssertEqual(stoppedAgain.operation, nextStop.operationUUID)
                    let firstStartGeneration = try XCTUnwrap(finalStatus.nodes[workerID]?.binding.generation)
                    XCTAssertEqual(stoppedAgain.nodes[workerID]?.binding.generation, firstStartGeneration + 1)
                    let superseded = try await start(stopController(), confirmation: approved.clusterPlanSHA256)
                    XCTAssertEqual(superseded.exitCode, CLIExitCode.confirmationMismatch.rawValue)
                    let secondStartController = stopController()
                    let nextStartPreview = try await start(secondStartController, confirmation: nil)
                    XCTAssertEqual(nextStartPreview.exitCode, 0, nextStartPreview.standardError)
                    let nextStart = try JSONDecoder().decode(StopPreview.self, from: Data(nextStartPreview.standardOutput.utf8))
                    XCTAssertNotEqual(nextStart.clusterPlanSHA256, approved.clusterPlanSHA256)
                    let secondStart = try await start(secondStartController, confirmation: nextStart.clusterPlanSHA256)
                    guard secondStart.exitCode == 0 else {
                        let diagnostics = try [controlStore, workerStore].map { store in
                            try store.operationGroups.loadAll().filter { $0.operationID == nextStart.operationUUID.uuidString.lowercased() }.map {
                                "\($0.status):\($0.checkpoint):\($0.manualRecoveryHintRedacted)"
                            }
                        }
                        XCTFail(secondStart.standardOutput + secondStart.standardError + " groups=\(diagnostics)")
                        return
                    }
                    let startedAgain = try XCTUnwrap(reopened.projectStatus(project: preview.projectUUID, authority: authority))
                    XCTAssertEqual(startedAgain.operationKind, "start")
                    XCTAssertEqual(startedAgain.operation, nextStart.operationUUID)
                    XCTAssertEqual(startedAgain.nodes[workerID]?.binding.generation, firstStartGeneration + 2)
                    let recordedControl = try await control.runtime.recordedActions().map(\.kind)
                    let recordedWorker = try await worker.runtime.recordedActions().map(\.kind)
                    XCTAssertEqual(recordedControl, ["create", "start", "stop", "start", "stop", "start"])
                    XCTAssertEqual(recordedWorker, ["create", "start", "stop", "start", "stop", "start"])
                }
                if startControl {
                    try await self.verifyControlStart(stopped: stopped, schedule: schedule, authority: authority,
                        controlEnvironment: controlEnvironment, control: control, workerID: workerID,
                        workerLeaf: session.worker.certificateSHA256, store: controlStore, subject: subject, path: path)
                }
                if startWorker {
                    let retained = try XCTUnwrap(workerOwners.first)
                    let prior = try XCTUnwrap(stopped.entry.assignments[workerID])
                    let localStop = try XCTUnwrap(stopped.entry.assignments[authority.controlNodeUUID])
                    let offer = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: preview.projectUUID,
                        generation: prior.generation + 1, fencingToken: UUID(), inputs: stopped.entry.inputs)
                    let operation = UUID()
                    let generations = [workerID: offer.generation, authority.controlNodeUUID: localStop.generation]
                    let start = ClusterWorkerPlanSliceRequest.Start(predecessor: prior,
                        previousOperationUUID: stopped.entry.operationUUID, previousKind: .stop)
                    let wrongKind = ClusterWorkerPlanSliceRequest.Start(predecessor: prior,
                        previousOperationUUID: stopped.entry.operationUUID, previousKind: .down)
                    XCTAssertThrowsError(try workerPlanner.previewStart(
                        options: .init(command: .start, stateDatabasePath: workerStore.path, dryRun: true),
                        offer: offer, operationUUID: operation, assignmentGenerations: generations, start: wrongKind, authority: workerAuthority
                    )) { XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment) }
                    let request = try ClusterWorkerPlanSliceRequest(targetNodeUUID: workerID, operationUUID: operation,
                        offer: offer, command: .start, timeoutSeconds: 30, parallelism: 1, assignmentGenerations: generations, start: start)
                    let hash = try await session.planSlice(request, timeout: timeout)
                    do {
                        _ = try await session.executeSlice(request, confirmation: hash, timeout: .seconds(15))
                        XCTFail("Expected the first Start reply to be dropped.")
                    } catch {
                        XCTAssertFalse(loseStartReceipt.withLock { $0 })
                    }
                    let replayedStart = try await session.executeSlice(request, confirmation: hash, timeout: .seconds(15))
                    XCTAssertEqual(replayedStart.status, .alreadySucceeded)
                    let final = try await worker.runtime.recordedActions().map(\.kind)
                    XCTAssertEqual(final, ["create", "start", "stop", "start"])
                    let owners = try workerStore.ownership.clusterContainers(projectUUID: preview.projectUUID, nodeUUID: workerID)
                    XCTAssertEqual(owners.map(\.resourceUUID), [retained.resourceUUID])
                    XCTAssertEqual(owners.map(\.resourceIdentifier), [retained.resourceIdentifier])
                    XCTAssertEqual(owners.map(\.resourceGeneration), [retained.resourceGeneration])
                    XCTAssertEqual(owners.map(\.fencingToken), [retained.fencingToken])
                    let current = try XCTUnwrap(ClusterWorkerAssignmentJournal(store: workerStore).current(project: preview.projectUUID))
                    XCTAssertEqual(current.binding.fencingToken, offer.fencingToken)
                    XCTAssertEqual(current.clusterOperationUUID, operation)
                    let placement = try XCTUnwrap(retained.clusterPlacement)
                    let target = try ClusterDependencyTarget(projectUUID: preview.projectUUID, nodeUUID: workerID,
                        placementID: placement.placementID, placementEpoch: placement.epoch, assignmentGeneration: offer.generation)
                    let observationRequest = try ClusterWorkerReadinessCollection(targetNodeUUID: workerID, operationUUID: operation,
                        binding: current.binding, targets: [target])
                    let ready = try await session.collectReadiness(observationRequest, timeout: timeout, authorize: {})
                    XCTAssertEqual(ready.count, 1)
                    XCTAssertTrue(ready.allSatisfy { [.started, .ready].contains($0.state) })
                    XCTAssertEqual(ready.first?.resourceUUID?.uuidString.lowercased(), retained.resourceUUID)
                    let replicas = try await session.observeReplicas(observationRequest, timeout: timeout, authorize: {})
                    XCTAssertEqual(replicas.map(\.target), [target])
                    XCTAssertEqual(replicas.first?.observation?.lifecycle, .running)
                    XCTAssertEqual(replicas.first?.observation?.resourceUUID.uuidString.lowercased(), retained.resourceUUID)
                }
                return
            }
            let downCommand = DaemonClusterDownCommand(store: controlStore,
                dispatch: .init(repository: .init(store: controlStore), links: links), authorization: nil,
                controlEnvironment: { _ in controlEnvironment })
            let manifestPin = SHA256.hash(data: Data(manifest.utf8)).map { String(format: "%02x", $0) }.joined()
            let downPreview = try await downCommand.run(.init(command: .down, manifestPath: path, dryRun: true, cluster: true,
                timeoutSeconds: 30, parallelism: 1, output: .json, manifestSHA256: manifestPin), text: manifest, subject: subject, caller: nil)
            struct DownPreview: Decodable { let clusterPlanSHA256: String; let operationUUID: UUID }
            let down = try JSONDecoder().decode(DownPreview.self, from: Data(downPreview.standardOutput.utf8))
            let downResult = try await downCommand.run(.init(command: .down, manifestPath: path, confirmationPlanSHA256: down.clusterPlanSHA256,
                dryRun: false, cluster: true, timeoutSeconds: 30, parallelism: 1, output: .json, manifestSHA256: manifestPin),
                text: manifest, subject: subject, caller: nil)
            struct DownReceipt: Decodable { let retryArguments: [String] }
            let downReceipt = try JSONDecoder().decode(DownReceipt.self, from: Data(downResult.standardOutput.utf8))
            guard case .lifecycle(let retryDown) = try CLICommand.parse(arguments: downReceipt.retryArguments) else {
                throw ClusterAssignmentStateError.invalidBinding
            }
            XCTAssertEqual(retryDown.manifestSHA256, manifestPin)
            let localAfterDown = try await control.runtime.recordedActions().map(\.kind)
            let remoteAfterDown = try await worker.runtime.recordedActions().map(\.kind)
            XCTAssertEqual(downResult.exitCode, 0, downResult.standardOutput + downResult.standardError
                + " control=\(localAfterDown) worker=\(remoteAfterDown)")
            let reopened = SQLiteStateStore(configuration: controlStore.configuration)
            let stoppedPage = try status(store: reopened, project: preview.projectUUID,
                                         links: links, actor: statusActor, controlEnvironment: controlEnvironment)
            XCTAssertEqual(stoppedPage.operationUUID, down.operationUUID)
            XCTAssertEqual(stoppedPage.operationKind, "down")
            let stoppedReplica = try XCTUnwrap(stoppedPage.replicas.first { $0.nodeUUID == fixture.workerID })
            XCTAssertEqual(stoppedReplica.observationStatus, "observed")
            XCTAssertEqual(stoppedReplica.observation?.lifecycle, .stopped)
            XCTAssertEqual(stoppedReplica.observation?.resourceUUID, running.observation?.resourceUUID)
            if let initialEvents {
                let refused = try workerLogs(store: reopened)
                XCTAssertNotEqual(refused.exitCode, 0)
                XCTAssertTrue(refused.standardError.contains("This replica has no verified current assignment."), refused.standardError)
                XCTAssertTrue(refused.standardOutput.isEmpty)
                let resumed = try await collectAssignmentEvents(store: reopened, links: links, link: link,
                    operation: down.operationUUID, after: XCTUnwrap(initialEvents.nextCursor))
                XCTAssertTrue(Set(initialEvents.events.map(\.event.id)).isDisjoint(with: resumed.events.map(\.event.id)))
                try requireClusterMetrics(control: reopened, worker: workerStore, node: workerID,
                    linkOperation: session.clusterOperationUUID, assignments: [preview.operationUUID, down.operationUUID])
            }

            guard let removalMode else { return }
            let cleanup = removalMode == .cleanup
            let controlJournal = ClusterInitialUpJournal(store: controlStore)
            let stopped = try XCTUnwrap(controlJournal.loadTeardown(project: preview.projectUUID, schedule: schedule, authority: authority))
            XCTAssertEqual(stopped.nextWave, schedule.waves.count)
            let actor = LocalSubject(identifier: subject, userID: 501, codeIdentityHash: peer.codeDirectoryHash)
            func remove(_ command: DaemonClusterLifecycleCommand, confirmation: String?) async throws -> CLIRunResult {
                let args = ["rm", path, "--cluster", "--timeout", "30", "--parallelism", "1", "--output", "json", "--manifest-sha256", manifestPin]
                    + (confirmation.map { ["--confirm-plan", $0] } ?? ["--dry-run"])
                let route = try CLIControlRoute.classify(arguments: args)
                    .withAuthorizationScope(.init(projectIdentifier: preview.projectUUID.uuidString.lowercased(), resourceIdentifier: nil))
                let caller = ClusterLifecycleCaller(request: .init(requestID: UUID().uuidString.lowercased(), operation: route.operation,
                    timeoutMilliseconds: 30_000, body: route.requestBody()), actor: actor)
                guard case .lifecycle(let options) = try CLICommand.parse(arguments: args) else {
                    throw ClusterAssignmentStateError.invalidBinding
                }
                return try await command.run(options, text: manifest, subject: subject, caller: caller)
            }
            func removalController() -> DaemonClusterLifecycleCommand {
                let authorization = DaemonClusterInitialUpAuthorization(store: controlStore, rbac: .init(repository: controlStore.rbac),
                    admission: .init(repository: controlStore.admission))
                return DaemonClusterLifecycleCommand(store: controlStore, links: links, authorization: authorization,
                    controlEnvironment: { _ in controlEnvironment }, auditRecorder: lifecycleAudit)
            }
            func clusterCleanup(_ command: DaemonClusterLifecycleCommand, token: String?) throws -> CLIRunResult {
                let arguments = ["cleanup", path] + (token.map { ["--confirm-cleanup", $0] } ?? ["--dry-run"])
                let route = try CLIControlRoute.classify(arguments: arguments)
                    .withAuthorizationScope(.init(projectIdentifier: preview.projectUUID.uuidString.lowercased(), resourceIdentifier: nil))
                let caller = ClusterLifecycleCaller(request: .init(requestID: UUID().uuidString.lowercased(), operation: route.operation,
                    timeoutMilliseconds: 30_000, body: route.requestBody()), actor: actor)
                var environment = controlEnvironment.authorizingClusterLifecycle(as: subject, caller: caller)
                environment.readTextFile = { _ in manifest }
                environment.runClusterCleanup = { request, caller in try await command.runCleanup(request, caller: caller) }
                return HostwrightCLI.run(arguments: arguments, environment: environment)
            }
            func execute(_ command: DaemonClusterLifecycleCommand, confirmation: String?) async throws -> CLIRunResult {
                if cleanup { return try clusterCleanup(command, token: confirmation) }
                return try await remove(command, confirmation: confirmation)
            }
            let command = removalController()
            if cleanup {
                try controlStore.withValidatedConnection {
                    try $0.run("UPDATE ownership_records SET cleanup_eligible = 0 WHERE node_uuid = ?",
                               bindings: [.text(authority.controlNodeUUID.uuidString.lowercased())])
                }
                let refused = try clusterCleanup(command, token: nil)
                XCTAssertNotEqual(refused.exitCode, 0, refused.standardOutput)
                XCTAssertTrue(refused.standardError.contains("ineligible for cleanup"), refused.standardError)
                try controlStore.withValidatedConnection {
                    try $0.run("UPDATE ownership_records SET cleanup_eligible = 1 WHERE node_uuid = ?",
                               bindings: [.text(authority.controlNodeUUID.uuidString.lowercased())])
                }
            }
            let previewResult = try await execute(command, confirmation: nil)
            XCTAssertEqual(previewResult.exitCode, 0, previewResult.standardOutput + previewResult.standardError)
            let confirmation: String
            if cleanup {
                let lines = previewResult.standardOutput.split(separator: "\n")
                XCTAssertEqual(lines.filter { $0.contains(" cleanup-node-") }.count, 2)
                confirmation = try XCTUnwrap(lines.first?.split(separator: " ").last.map(String.init))
                XCTAssertTrue(confirmation.hasPrefix(ClusterCleanupRequest.confirmationPrefix))
                let rmPreview = try await remove(command, confirmation: nil)
                let rmDigest = try JSONDecoder().decode(DownPreview.self, from: Data(rmPreview.standardOutput.utf8)).clusterPlanSHA256
                let swapped = try clusterCleanup(command, token: ClusterCleanupRequest.confirmationPrefix + rmDigest)
                XCTAssertEqual(swapped.exitCode, CLIExitCode.confirmationMismatch.rawValue)
                XCTAssertNil(try controlJournal.loadRemoval(project: preview.projectUUID, schedule: schedule, authority: authority))
            } else {
                confirmation = try JSONDecoder().decode(DownPreview.self, from: Data(previewResult.standardOutput.utf8)).clusterPlanSHA256
            }
            if cleanup {
                changeLeafOnDispatch.withLock { $0 = .remove }
                let staleLeaf = try await execute(command, confirmation: confirmation)
                XCTAssertEqual(staleLeaf.exitCode, CLIExitCode.partialFailure.rawValue, staleLeaf.standardOutput + staleLeaf.standardError)
                XCTAssertNil(changeLeafOnDispatch.withLock { $0 })
                XCTAssertTrue(links.areCurrent([link]))
                let workerActions = try await worker.runtime.recordedActions().map(\.kind)
                XCTAssertEqual(workerActions, ["create", "start", "stop"])
                XCTAssertEqual(lifecycleDispatches.withLock { $0["remove", default: 0] }, 0, "The stale worker received a cleanup request.")
                XCTAssertTrue(loseWorkerReceipt.withLock { $0 })
                try setWorkerLeaf(session.worker.certificateSHA256)
            }
            let first = try await execute(command, confirmation: confirmation)
            XCTAssertEqual(first.exitCode, CLIExitCode.partialFailure.rawValue, first.standardOutput + first.standardError)
            XCTAssertFalse(loseWorkerReceipt.withLock { $0 })
            let partial = try XCTUnwrap(controlJournal.loadRemoval(project: preview.projectUUID, schedule: schedule, authority: authority))
            XCTAssertEqual(partial.completedNodes, [authority.controlNodeUUID])
            let replayed = try await execute(removalController(), confirmation: confirmation)
            XCTAssertEqual(replayed.exitCode, 0, replayed.standardOutput + replayed.standardError)
            let savedRemoval = try XCTUnwrap(controlJournal.loadRemoval(project: preview.projectUUID, schedule: schedule, authority: authority))
            let plan = savedRemoval.plan
            XCTAssertEqual(plan.purpose, cleanup ? .cleanup : nil)
            let removal = ClusterControlRemoval(plan: plan, schedule: schedule)
            let localNode = try XCTUnwrap(plan.nodes.first { $0.nodeUUID == authority.controlNodeUUID })
            let workerNode = try XCTUnwrap(plan.nodes.first { $0.nodeUUID == workerID })
            let recorded = try await worker.runtime.recordedActions()
            XCTAssertEqual(recorded.map(\.kind), ["create", "start", "stop", "remove"])
            XCTAssertTrue(try workerStore.ownership.clusterContainers(projectUUID: preview.projectUUID, nodeUUID: workerID).isEmpty)
            func target(_ node: ClusterInitialUpJournal.RemovalPlan.Node) throws -> ClusterDependencyTarget {
                let placement = try XCTUnwrap(schedule.waves.joined().first { $0.nodeUUID == node.nodeUUID })
                return try .init(projectUUID: preview.projectUUID, nodeUUID: node.nodeUUID,
                    placementID: placement.placementID, placementEpoch: placement.epoch, assignmentGeneration: node.binding.generation)
            }
            let localAbsence = try await ClusterAssignedReadinessCollection(store: controlStore,
                runtime: controlEnvironment.runtimeAdapterForProvider, allowRecordingInventory: true)
                .collectControlRemoval([target(localNode)], binding: localNode.binding, removal: removal, authority: authority, authorize: {})
            XCTAssertEqual(localAbsence.map(\.state), [.removed])
            let request = try ClusterWorkerReadinessCollection(targetNodeUUID: workerID, operationUUID: plan.operationUUID,
                binding: workerNode.binding, targets: [target(workerNode)])
            let workerAbsence = try await session.collectReadiness(request, timeout: timeout, authorize: {})
            XCTAssertEqual(workerAbsence.map(\.state), [.removed])
            XCTAssertEqual(savedRemoval.completedNodes, Set([authority.controlNodeUUID, workerID]))
            let terminalReplay = try await execute(removalController(), confirmation: confirmation)
            try verifyRemovalReceipts([previewResult, first, replayed, terminalReplay], down: stopped.entry, cleanup: cleanup, manifestPin: manifestPin)
            let localAfterRemoval = try await control.runtime.recordedActions()
            XCTAssertEqual(localAfterRemoval.map(\.kind), ["create", "start", "stop", "remove"])
            XCTAssertTrue(try controlStore.ownership.clusterContainers(projectUUID: preview.projectUUID,
                nodeUUID: authority.controlNodeUUID).isEmpty)
        }
    }

    private func verifyControlStart(
        stopped: ClusterInitialUpJournal.Teardown, schedule: ClusterDownReplicaSchedule,
        authority: ClusterWorkerRemovalAuthority, controlEnvironment: CLIEnvironment, control: HostwrightTestRuntimeCommand.Node,
        workerID: UUID, workerLeaf: String, store: SQLiteStateStore, subject: String, path: String
    ) async throws {
        let node = authority.controlNodeUUID
        let project = stopped.entry.projectUUID
        let operation = UUID()
        let owners = try store.ownership.clusterContainers(projectUUID: project, nodeUUID: node)
        XCTAssertEqual(owners.count, 1)
        let offers = try stopped.entry.assignments.mapValues { prior in
            try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: project, generation: prior.generation + 1,
                fencingToken: UUID(), inputs: stopped.entry.inputs)
        }
        let local = try XCTUnwrap(offers[node])
        let worker = try XCTUnwrap(offers[workerID])
        let planner = ClusterWorkerLifecyclePlanning(environment: controlEnvironment)
        let preview = try planner.previewControlStart(options: .init(command: .start, manifestPath: path, dryRun: true,
            timeoutSeconds: 30, parallelism: 1), offer: local, operationUUID: operation, assignmentGenerations: offers.mapValues(\.generation),
            stopped: stopped, schedule: schedule, authority: authority)
        XCTAssertEqual(preview.nodes.map(\.resourceIdentifier), owners.map(\.resourceIdentifier))
        let localNode = ClusterInitialUpJournal.RetainedStartPlan.Node(nodeUUID: node,
            binding: try local.confirmed(nodePlanSHA256: preview.planSHA256), serverSHA256: nil)
        let workerNode = ClusterInitialUpJournal.RetainedStartPlan.Node(nodeUUID: workerID,
            binding: try worker.confirmed(nodePlanSHA256: String(repeating: "d", count: 64)), serverSHA256: workerLeaf)
        let plan = ClusterInitialUpJournal.RetainedStartPlan(projectUUID: project, operationUUID: operation,
            previousOperationUUID: stopped.previousOperationUUID, teardownOperationUUID: stopped.entry.operationUUID,
            teardownKind: stopped.kind, teardownPlanSHA256: stopped.entry.planSHA256, teardownScheduleSHA256: try schedule.sha256(),
            options: .init(authority: authority, subject: subject, timeoutSeconds: 30, parallelism: 1, controlManifestPath: path),
            operatorGeneration: 1, nodes: [localNode, workerNode])
        let journal = ClusterInitialUpJournal(store: store)
        _ = try journal.beginRetainedStart(plan, confirmation: plan.sha256(), schedule: schedule, authority: authority,
            controlIntent: LifecycleSagaExecutor.acceptedWorkerIntent(preview))
        let start = ClusterControlStart(plan: plan, schedule: schedule)
        let options = LifecycleCLIOptions(command: .start, manifestPath: path, confirmationPlanSHA256: preview.planSHA256,
            dryRun: false, timeoutSeconds: 30, parallelism: 1)
        let owner = try XCTUnwrap(owners.first)
        let placement = try XCTUnwrap(owner.clusterPlacement)
        let target = try ClusterDependencyTarget(projectUUID: project, nodeUUID: node, placementID: placement.placementID,
            placementEpoch: placement.epoch, assignmentGeneration: localNode.binding.generation)
        let readiness = ClusterAssignedReadinessCollection(store: store, runtime: controlEnvironment.runtimeAdapterForProvider,
            allowRecordingInventory: true)
        let before = try await readiness.collectControlStart([target], binding: localNode.binding, start: start, authority: authority, authorize: {})
        XCTAssertEqual(before.map(\.state), [.unavailable])
        let initial = try await planner.executeControlStart(options: options, start: start, authority: authority, authorize: {})
        XCTAssertEqual(initial.status, .succeeded)
        let ready = try await readiness.collectControlStart([target], binding: localNode.binding, start: start, authority: authority, authorize: {})
        XCTAssertEqual(ready.count, 1)
        XCTAssertTrue(ready.allSatisfy { [.started, .ready].contains($0.state) })
        XCTAssertEqual(ready.first?.resourceUUID?.uuidString.lowercased(), owner.resourceUUID)
        let reopenedStore = SQLiteStateStore(configuration: store.configuration)
        let reopened = ClusterInitialUpJournal(store: reopenedStore)
        let pending = try XCTUnwrap(reopened.loadRetainedStart(project: project, after: stopped.entry.operationUUID,
            schedule: schedule, authority: authority))
        XCTAssertTrue(pending.completedNodes.isEmpty)
        let replay = try await ClusterWorkerLifecyclePlanning(environment: controlEnvironment)
            .executeControlStart(options: options, start: .init(plan: pending.plan, schedule: schedule), authority: authority, authorize: {})
        XCTAssertEqual(replay.status, .alreadySucceeded)
        let completed = try reopened.recordRetainedStartReceipt(plan, node: localNode, schedule: schedule, authority: authority)
        XCTAssertEqual(completed.completedNodes, [node])
        let actions = try await control.runtime.recordedActions().map(\.kind)
        XCTAssertEqual(actions, ["create", "start", "stop", "start"])
        let retained = try reopenedStore.ownership.clusterContainers(projectUUID: project, nodeUUID: node)
        XCTAssertEqual(retained.map(\.resourceUUID), owners.map(\.resourceUUID))
        XCTAssertEqual(retained.map(\.resourceGeneration), owners.map(\.resourceGeneration))
        XCTAssertEqual(retained.map(\.fencingToken), owners.map(\.fencingToken))
    }
}

private struct RecordedFixtureSecretResolver: HostwrightSecretResolving {
    let value: HostwrightSecretValue

    func resolve(
        reference: HostwrightSecretReference, for scope: HostwrightSecretWorkloadScope, environmentKey: String, at resolutionTime: Date
    ) throws -> HostwrightSecretResolution {
        guard reference == (try HostwrightSecretReference(service: "recorded-rehearsal", account: "value")),
              scope.serviceName == "web", environmentKey == "TOKEN" else {
            throw ClusterSecretBindingError.bindingMismatch
        }
        return .init(value: value, metadata: try .init(
            providerID: "rehearsal-test", providerKind: .keychain, version: "1", observedAt: resolutionTime
        ))
    }
}
#endif
