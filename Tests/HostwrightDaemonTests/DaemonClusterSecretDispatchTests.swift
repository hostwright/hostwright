import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightCommandTransport
import HostwrightControlPlane
import HostwrightCore
import HostwrightManifest
import HostwrightPolicy
import HostwrightReconciler
import HostwrightScheduler
import HostwrightSecrets
@testable import HostwrightState
import Synchronization
import XCTest
@testable import HostwrightDaemon

final class DaemonClusterSecretDispatchTests: XCTestCase {
    func testDisablingWorkerSecretDeliveryPreservesCleanupStorage() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-secret-cleanup-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SQLiteStateStore(path: root.appendingPathComponent("state.sqlite").path)
        let authorization = DaemonClusterInitialUpAuthorization(store: store,
            rbac: RBACAuthorizationEngine(repository: store.rbac), admission: AdmissionPolicyEngine(repository: store.admission))
        var environment = CLIEnvironment.live
        let links = DaemonClusterControlLinks()
        _ = HostwrightDaemonControlService.configureClusterControl(
            role: .worker, secretDeliveryEnabled: true, store: store, clusterKeychain: nil,
            links: links, authorization: authorization, environment: &environment
        )
        XCTAssertEqual(environment.clusterSecretDeliveryEnabled, true)
        XCTAssertNotNil(environment.clusterWorkerSecretStorage)

        _ = HostwrightDaemonControlService.configureClusterControl(
            role: .worker, secretDeliveryEnabled: false, store: store, clusterKeychain: nil,
            links: links, authorization: authorization, environment: &environment
        )
        XCTAssertEqual(environment.clusterSecretDeliveryEnabled, false)
        XCTAssertNotNil(environment.clusterWorkerSecretStorage)

        _ = HostwrightDaemonControlService.configureClusterControl(
            role: .standalone, store: store, clusterKeychain: nil,
            links: links, authorization: authorization, environment: &environment
        )
        XCTAssertNil(environment.clusterWorkerSecretStorage)

        #if HOSTWRIGHT_TEST_RUNTIME
        environment.clusterWorkerResetRuntimeMode = .isolatedRecording
        _ = HostwrightDaemonControlService.configureClusterControl(
            role: .worker, secretDeliveryEnabled: false, store: store, clusterKeychain: nil,
            links: links, authorization: authorization, environment: &environment
        )
        XCTAssertEqual(environment.clusterSecretDeliveryEnabled, false)
        XCTAssertNil(environment.clusterWorkerSecretStorage)
        #endif
    }

    func testPolicyGatesPlacementAndValueDeliveryAcrossAnEnrolledLink() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-secret-dispatch-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        let workerStore = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        try store.migrate()
        try workerStore.migrate()
        let controlAudit = TamperEvidentAuditTrail(store: store, keyStore: InMemoryAuditSigningKeyStore())
        let workerAudit = TamperEvidentAuditTrail(store: workerStore, keyStore: InMemoryAuditSigningKeyStore())
        let dropFirstReceipt = Mutex(true)
        enum DeliveryFault: Error { case lostReceipt }
        let workerAuditHook = ClusterReadAuditHook(trail: workerAudit) { event in
            if event.reasonCode == "cluster.secret.delivery.installed",
               dropFirstReceipt.withLock({ drop in defer { drop = false }; return drop }) {
                throw DeliveryFault.lostReceipt
            }
        }
        let worker = try MeasuredWorkerLink(controlStore: store)
        let node = worker.workerID
        let controlAuthority = worker.authority
        let workerAuthority = try ClusterWorkerAssignmentAuthority(
            clusterUUID: controlAuthority.clusterUUID, nodeUUID: node, controlNodeUUID: controlAuthority.controlNodeUUID,
            caSHA256: controlAuthority.authoritySHA256, certificateGeneration: controlAuthority.authorityGeneration,
            membershipEpoch: controlAuthority.membershipEpoch, controlRelease: HostwrightIdentity.version,
            expiresAt: Date().addingTimeInterval(120)
        )
        try workerStore.withValidatedConnection {
            try $0.run("""
                INSERT INTO cluster_membership (singleton, cluster_uuid, node_uuid, control_node_uuid, ca_certificate_sha256,
                    certificate_generation, membership_epoch) VALUES (1, ?, ?, ?, ?, ?, ?)
                """, bindings: [.text(controlAuthority.clusterUUID.uuidString.lowercased()), .text(node.uuidString.lowercased()),
                    .text(controlAuthority.controlNodeUUID.uuidString.lowercased()), .text(controlAuthority.authoritySHA256),
                    .int64(controlAuthority.authorityGeneration), .int64(controlAuthority.membershipEpoch)])
        }
        let workerJournal = ClusterWorkerAssignmentJournal(store: workerStore)
        let bindings = ClusterSecretBindingRepository(store: workerStore)
        let installed = Mutex<[UUID: HostwrightSecretValue]>([:])
        let installer = ClusterWorkerSecretInstallation(store: workerStore, storage: .init(
            read: { _, item in
                guard let value = installed.withLock({ $0[item] }) else { throw SecretStoreError.notFound("Fixture item is absent.") }
                return value
            },
            create: { _, value, item in
                try installed.withLock {
                    guard $0[item] == nil else { throw SecretStoreError.duplicate("Fixture item already exists.") }
                    $0[item] = value
                }
            },
            delete: { _, item in installed.withLock { $0[item] = nil } }
        ))
        let subject = "secret-delivery-fixture"
        let identity = CodeIdentity(teamIdentifier: "TESTTEAM01", signingIdentifier: "hostwright-secret-fixture",
                                    codeDirectoryHash: String(repeating: "a", count: 40), validationMode: .installedRequirement)
        let timestamp = ISO8601DateFormatter().string(from: Date())
        try store.controlIdentities.bootstrap(ControlPeerIdentityRecord(
            subjectID: subject, userID: 501, codeIdentity: identity, declaredBySubjectID: subject, declaredAt: timestamp, updatedAt: timestamp
        ))
        try store.rbac.bootstrapDefaultRolesAndOwner(subjectID: subject, timestamp: timestamp)
        let actor = LocalSubject(identifier: subject, userID: 501, codeIdentityHash: identity.codeDirectoryHash)
        let project = try XCTUnwrap(UUID(uuidString: HostwrightResourceUUID.legacy(kind: "project", identifier: "project-secret-fixture")))
        let placement = ClusterReplicaPlacement(serviceName: "web", replicaIndex: 0, nodeUUID: node, epoch: 1)
        let workload = try XCTUnwrap(UUID(uuidString: placement.placementID(projectUUID: project)))
        let digest = String(repeating: "b", count: 64)
        let value = try HostwrightSecretValue("ephemeral-fixture-\(UUID())")
        let events = DispatchEvents()
        let links = DaemonClusterControlLinks()
        let roster = ClusterNodeRepository(store: store)
        let repository = ClusterWorkerRemovalRepository(store: store)
        let policy = ClusterSecretPolicyRepository(store: store)
        let policyScope = ClusterSecretPolicyScope(nodeUUID: node, projectUUID: nil)
        let withdrawBeforeExecute = Mutex(true)
        let controlAuditHook = ClusterReadAuditHook(trail: controlAudit) { event in
            if event.reasonCode == "cluster.assignment.up.issued",
               withdrawBeforeExecute.withLock({ enabled in defer { enabled = false }; return enabled }) {
                try policy.set(allowed: false, scope: .init(nodeUUID: node, projectUUID: project))
            }
        }
        let command = DaemonClusterLifecycleCommand(
            store: store, links: links, authorization: .init(
                store: store, rbac: RBACAuthorizationEngine(repository: store.rbac), admission: AdmissionPolicyEngine(repository: store.admission)
            ), auditRecorder: controlAuditHook, secretResolver: { FixtureSecretResolver(project: project, workload: workload, value: value, events: events) }
        )
        let manifest = """
            version: 3
            project: secret-fixture
            services:
              web:
                image: registry.example/api@sha256:\(digest)
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
                secretEnv:
                  TOKEN: keychain://fixture/private-reference
            """
        let options = LifecycleCLIOptions(command: .up, manifestPath: "secret-fixture.yaml", dryRun: true, cluster: true, output: .json)
        @Sendable func plannedSlice(_ request: ClusterWorkerPlanSliceRequest) throws -> LifecyclePlan {
            let offer = try XCTUnwrap(request.offer)
            let placementScope = try ClusterOwnershipPlacement(nodeUUID: node, placementID: workload, epoch: 1)
            let fence = offer.fencingToken.uuidString.lowercased()
            let key = workload.uuidString.lowercased()
            let create = try LifecyclePlanNode(key: "create-web", action: .create, serviceName: "web", resourceIdentifier: "fixture-web",
                resourceUUID: key, resourceGeneration: 1, fencingToken: fence, clusterPlacement: placementScope)
            let start = try LifecyclePlanNode(key: "start-web", action: .start, serviceName: "web", resourceIdentifier: "fixture-web",
                resourceUUID: key, resourceGeneration: 1, fencingToken: fence, dependencies: [create.key], clusterPlacement: placementScope)
            return try LifecyclePlan(command: .up, projectID: "project-secret-fixture", projectName: "secret-fixture",
                projectResourceUUID: offer.projectUUID.uuidString.lowercased(), projectGeneration: 1,
                providerID: .appleContainerization, providerGeneration: 1, manifestSHA256: offer.inputs.manifestSHA256,
                observationSHA256: digest, capabilitySHA256: digest, nodes: [create, start],
                clusterScope: .init(nodeUUID: node, assignmentGeneration: offer.generation, placementMapSHA256: offer.inputs.placementMapSHA256,
                                    fencingToken: offer.fencingToken, operationUUID: request.operationUUID, remoteGates: []))
        }
        try await worker.withSession(workerStore: workerStore, planSlice: { request, _ in
            try plannedSlice(request).planSHA256
        }, executeSlice: { slice, confirmation, _, requireLive in
            try requireLive()
            let assignment = try XCTUnwrap(workerJournal.current(project: project))
            let expected = try ClusterSecretBindingScope(assignmentUUID: assignment.binding.assignmentUUID, projectUUID: project,
                nodeUUID: node, workloadUUID: workload, generation: 1, serviceName: "web", name: "TOKEN")
            guard try bindings.phase(expected, for: assignment) == .installed,
                  installed.withLock({ $0[expected.bindingUUID]?.utf8Data }) == value.utf8Data else {
                throw ClusterSecretBindingError.missing
            }
            events.append("execute")
            return .init(status: .succeeded, operationUUID: slice.operationUUID, nodePlanSHA256: confirmation)
        }, pressureProbe: NominalWorkerPressure(), stageSecrets: { slice, confirmation, _, requireLive in
            try requireLive()
            let offer = try XCTUnwrap(slice.offer)
            let scope = try ClusterSecretBindingScope(
                assignmentUUID: offer.assignmentUUID, projectUUID: offer.projectUUID, nodeUUID: node,
                workloadUUID: workload, generation: 1, serviceName: "web", name: "TOKEN"
            )
            let plan = try plannedSlice(slice)
            let binding = try offer.confirmed(nodePlanSHA256: confirmation)
            XCTAssertEqual(plan.planSHA256, confirmation)
            _ = try workerJournal.accept(binding, inputs: offer.inputs, operationUUID: slice.operationUUID, authority: workerAuthority,
                                         intent: try LifecycleSagaExecutor.acceptedWorkerIntent(plan), requireLiveSession: requireLive)
            events.append("stage")
            if events.withdrawPolicy.withLock({ $0 }) {
                try store.withValidatedConnection { connection in
                    try connection.run("UPDATE cluster_secret_policy SET allowed = 0 WHERE node_uuid = ?",
                                       bindings: [.text(node.uuidString.lowercased())])
                }
            }
            return ClusterWorkerSecretStageReceipt(
                operationUUID: slice.operationUUID, nodeUUID: node, assignmentUUID: offer.assignmentUUID,
                nodePlanSHA256: confirmation, bindings: [scope]
            )
        }, authorizeSecretInstall: { request, _, requireLive in
            try requireLive()
            XCTAssertEqual(request.scope.workloadUUID, workload)
            XCTAssertEqual(request.scope.nodeUUID, node)
            XCTAssertEqual(request.scope.name, "TOKEN")
            let activate = try await installer.authorize(request, authority: workerAuthority, requireLiveSession: requireLive)
            return { incoming in
                try requireLive()
                XCTAssertTrue(incoming.utf8Data == value.utf8Data)
                try await activate(incoming)
                events.append("install")
            }
        }, workerExecutionAudit: workerAuditHook) { session, timeout in
            let link = DaemonClusterControlLinks.Link(target: .init(nodeUUID: node, address: "127.0.0.1:4431",
                serverSHA256: session.worker.certificateSHA256), authority: worker.authority, session: session)
            _ = try await DaemonClusterHeartbeats.registerMeasuredLink(
                link, repository: repository, roster: roster, links: links, events: store.events, timeout: timeout
            )
            do {
                _ = try await command.run(options, text: manifest, subject: subject)
                XCTFail("An ungranted worker must be excluded from secret placement.")
            } catch let error as HostwrightDiagnostic {
                XCTAssertEqual(error.code, .secretDenied)
            }
            XCTAssertTrue(events.snapshot.isEmpty)
            try policy.set(allowed: true, scope: policyScope)
            XCTAssertFalse(try policy.allowsWorker(node, projectUUID: project))
            let output = try await command.run(options, text: manifest, subject: subject)
            let plan = try JSONDecoder().decode(Preview.self, from: Data(output.standardOutput.utf8))
            XCTAssertEqual(plan.nodeUUID, node)
            let confirmed = LifecycleCLIOptions(
                command: .up, manifestPath: "secret-fixture.yaml", confirmationPlanSHA256: plan.clusterPlanSHA256,
                dryRun: false, cluster: true, output: .json
            )
            let route = try CLIControlRoute.classify(arguments: [
                "up", "secret-fixture.yaml", "--cluster", "--confirm-plan", plan.clusterPlanSHA256, "--output", "json"
            ]).withAuthorizationScope(.init(projectIdentifier: project.uuidString.lowercased(), resourceIdentifier: nil))
            let caller = ClusterLifecycleCaller(request: .init(
                requestID: project.uuidString.lowercased(), operation: route.operation, timeoutMilliseconds: 30_000, body: route.requestBody()
            ), actor: actor)
            try policy.set(allowed: false, scope: policyScope)
            do {
                _ = try await command.run(confirmed, text: manifest, subject: subject, caller: caller)
                XCTFail("A withdrawn grant must refuse the confirmation before persisting worker assignments.")
            } catch let error as HostwrightDiagnostic {
                XCTAssertEqual(error.code, .secretDenied)
            }
            XCTAssertNil(try ClusterInitialUpJournal(store: store).load(project: project))
            XCTAssertTrue(events.snapshot.isEmpty)
            try policy.set(allowed: true, scope: policyScope)
            let held = try await command.run(confirmed, text: manifest, subject: subject, caller: caller)
            XCTAssertNotEqual(held.exitCode, 0)
            XCTAssertEqual(events.snapshot, ["stage"])
            XCTAssertTrue(installed.withLock { $0.isEmpty })
            events.withdrawPolicy.withLock { $0 = false }
            let scoped = try policy.resolve(node: node.uuidString, project: "secret-fixture")
            XCTAssertEqual(scoped, .init(nodeUUID: node, projectUUID: project))
            try policy.set(allowed: true, scope: scoped)
            XCTAssertTrue(try policy.allowsWorker(node, projectUUID: project))
            let unconfirmed = try await command.run(confirmed, text: manifest, subject: subject, caller: caller)
            XCTAssertNotEqual(unconfirmed.exitCode, 0)
            XCTAssertFalse(dropFirstReceipt.withLock { $0 })
            XCTAssertEqual(installed.withLock { $0.count }, 1)
            XCTAssertTrue(try store.events.loadAll().filter { $0.type == "cluster.secret.delivered" }.isEmpty)

            let withdrawn = try await command.run(confirmed, text: manifest, subject: subject, caller: caller)
            XCTAssertNotEqual(withdrawn.exitCode, 0)
            XCTAssertFalse(withdrawBeforeExecute.withLock { $0 })
            XCTAssertFalse(try policy.allowsWorker(node, projectUUID: project))
            XCTAssertFalse(events.snapshot.contains("execute"))
            XCTAssertEqual(installed.withLock { $0.count }, 1)
            try policy.set(allowed: true, scope: scoped)

            let completed = try await command.run(confirmed, text: manifest, subject: subject, caller: caller)
            XCTAssertEqual(completed.exitCode, 0, completed.standardError + completed.standardOutput)
            XCTAssertEqual(events.snapshot, ["stage", "stage", "resolve", "install", "stage", "resolve", "install", "stage", "resolve", "install", "execute"])
            func secretRecords(_ trail: TamperEvidentAuditTrail) throws -> [AuditRecord] {
                let bytes = try trail.exportVerified()
                XCTAssertEqual(try TamperEvidentAuditTrail.verifyExport(bytes).health, .healthy)
                let evidence = try JSONDecoder().decode(AuditExportBundle.self, from: bytes)
                for entry in evidence.records {
                    let preimage = try XCTUnwrap(Data(base64Encoded: entry.canonicalPreimageBase64))
                    XCTAssertNil(preimage.range(of: value.utf8Data))
                }
                return evidence.records.map(\.record).filter { $0.reasonCode.hasPrefix("cluster.secret.") }
            }
            let controllerSecrets = try secretRecords(controlAudit)
            let workerSecrets = try secretRecords(workerAudit)
            let controllerStage = controllerSecrets.filter { $0.reasonCode.hasPrefix("cluster.secret.stage.") }
            let workerStage = workerSecrets.filter { $0.reasonCode.hasPrefix("cluster.secret.stage.") }
            XCTAssertEqual(controllerStage.filter { $0.outcome == "issued" }.count, 4)
            XCTAssertEqual(workerStage.map(\.outcome), ["accepted", "staged", "accepted", "staged", "accepted", "staged", "accepted", "staged"])
            XCTAssertEqual(controllerStage.map(\.requestID), workerStage.map(\.requestID))
            XCTAssertEqual(controllerStage.map(\.operationRef), workerStage.map(\.operationRef))
            XCTAssertEqual(controllerStage.map(\.payloadDigest), workerStage.map(\.payloadDigest))
            XCTAssertEqual(Set(controllerStage.map(\.requestID)).count, 4)
            let controllerRecords = controllerSecrets.filter { $0.reasonCode.hasPrefix("cluster.secret.delivery.") }
            let workerRecords = workerSecrets.filter { $0.reasonCode.hasPrefix("cluster.secret.delivery.") }
            XCTAssertEqual(controllerRecords.map(\.outcome), ["issued", "unconfirmed", "issued", "installed", "issued", "installed"])
            XCTAssertEqual(workerRecords.map(\.outcome), ["accepted", "installed", "accepted", "installed", "accepted", "installed"])
            XCTAssertEqual(controllerRecords.map(\.requestID), workerRecords.map(\.requestID))
            XCTAssertEqual(controllerRecords.map(\.operationRef), workerRecords.map(\.operationRef))
            XCTAssertEqual(controllerRecords.map(\.payloadDigest), workerRecords.map(\.payloadDigest))
            XCTAssertEqual(Set(controllerRecords.map(\.requestID)).count, 3)
            XCTAssertEqual(installed.withLock { $0.count }, 1)
            let delivered = try store.events.loadAll().filter { $0.type == "cluster.secret.delivered" }
            XCTAssertEqual(delivered.count, 1)
            let workerDelivered = try workerStore.events.loadAll().filter { $0.type == "cluster.secret.delivered" }
            XCTAssertEqual(workerDelivered.map(\.payloadJSONRedacted), delivered.map(\.payloadJSONRedacted))
            let receipt = try XCTUnwrap(delivered.first)
            let deliveryEvent = try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(receipt.payloadJSONRedacted.utf8)) as? [String: String]
            )
            XCTAssertEqual(deliveryEvent["name"], "TOKEN")
            XCTAssertEqual(deliveryEvent["nodeUUID"]?.lowercased(), node.uuidString.lowercased())
            XCTAssertEqual(Set(deliveryEvent.keys), ["clusterOperationUUID", "nodeUUID", "name"])
            XCTAssertFalse(completed.standardOutput.contains(value.dataString()))
            XCTAssertFalse(completed.standardError.contains(value.dataString()))
            let databasePaths = [store.path, workerStore.path].flatMap { [$0, $0 + "-wal", $0 + "-shm"] }
            for path in databasePaths where FileManager.default.fileExists(atPath: path) {
                XCTAssertNil(try Data(contentsOf: URL(fileURLWithPath: path)).range(of: value.utf8Data))
            }
        }
    }

    func testWorkerReportedCapabilityCannotAuthorizeSecretPlacement() throws {
        let manifest = try ManifestValidator.validated("""
            version: 3
            project: policy-capability
            services:
              web:
                image: local/web:latest
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
              status:
                image: local/status:latest
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
            """)
        let admissions = try ManifestSchedulerAdmissionBridge.map(manifest: manifest, subjectID: "fixture")
        let protected = try XCTUnwrap(admissions.first { $0.serviceName == "web" }?.workloadID)
        let ordinary = try XCTUnwrap(admissions.first { $0.serviceName == "status" }?.workloadID)
        let unauthorized = UUID()
        let authorized = UUID()
        func node(_ id: UUID, capabilities: [String] = []) throws -> SchedulerNode {
            try SchedulerNode(snapshot: .init(
                nodeID: id, capacity: ResourceVector(["cpu": 4, "memory": 1_073_741_824]), allocation: .zero,
                architecture: "arm64", runtime: "linux-vm", provider: "apple-container-cli", capabilities: capabilities
            ))
        }
        let input = try DaemonClusterSecretPlacement.restrict(
            workloads: admissions.map(\.workload),
            nodes: [node(unauthorized, capabilities: ["cluster-secret-policy"]), node(authorized)], protectedWorkloads: [protected],
            allowed: { $0 == authorized }
        )
        let choice = try SchedulerEngine().plan(SchedulerEngineInput(pendingWorkloads: input.workloads, nodes: input.nodes))
        XCTAssertEqual(choice.workloadDecisions.first { $0.workloadID == protected }?.chosenNodeID, authorized)
        let withoutGrant = try SchedulerEngine().plan(SchedulerEngineInput(
            pendingWorkloads: input.workloads, nodes: input.nodes.filter { $0.nodeID == unauthorized }
        ))
        XCTAssertNil(withoutGrant.workloadDecisions.first { $0.workloadID == protected }?.chosenNodeID)
        XCTAssertEqual(withoutGrant.workloadDecisions.first { $0.workloadID == ordinary }?.chosenNodeID, unauthorized)
    }

    private struct Preview: Decodable {
        let clusterPlanSHA256: String
        let nodeUUID: UUID?
    }
}

private final class DispatchEvents: Sendable {
    private let values = Mutex<[String]>([])
    let withdrawPolicy = Mutex(true)
    var snapshot: [String] { values.withLock { $0 } }
    func append(_ value: String) { values.withLock { $0.append(value) } }
}

private struct FixtureSecretResolver: HostwrightSecretResolving {
    let project: UUID
    let workload: UUID
    let value: HostwrightSecretValue
    let events: DispatchEvents

    func resolve(
        reference: HostwrightSecretReference, for scope: HostwrightSecretWorkloadScope, environmentKey: String, at resolutionTime: Date
    ) throws -> HostwrightSecretResolution {
        XCTAssertEqual(reference, try HostwrightSecretReference(service: "fixture", account: "private-reference"))
        XCTAssertEqual(scope.projectID, project)
        XCTAssertEqual(scope.resourceID, workload)
        XCTAssertEqual(scope.generation, 1)
        XCTAssertEqual(scope.serviceName, "web")
        XCTAssertEqual(environmentKey, "TOKEN")
        events.append("resolve")
        return HostwrightSecretResolution(value: value, metadata: try .init(
            providerID: "fixture", providerKind: .keychain, version: "1", observedAt: resolutionTime
        ))
    }
}
