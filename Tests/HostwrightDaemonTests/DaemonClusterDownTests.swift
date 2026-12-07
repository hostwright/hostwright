import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightCommandTransport
import HostwrightControlPlane
import HostwrightCore
import HostwrightManifest
import HostwrightObservability
import HostwrightPolicy
import HostwrightReconciler
@testable import HostwrightState
import Synchronization
import XCTest
@testable import HostwrightDaemon

final class DaemonClusterDownTests: XCTestCase {
    private enum Scenario {
        case down, retiredDependency, retainedStatus, changedStatusAuthorization, unavailableStatus, fencedStatusReply
        case changedControlManifestPath, staleWorkerPlan
    }
    private enum StatusSample { case current, unavailable(Int64), earlier(Int64) }

    func testConfirmedDownResumesAReopenedControllerAfterTheFirstWorkerLosesItsReply() async throws {
        try await exerciseDown()
    }

    func testDownRetainsItsWaitWhenTheDependencyLinkRetiresDuringDelivery() async throws {
        try await exerciseDown(.retiredDependency)
    }

    func testClusterStatusKeepsTheOriginalObservationTimestampWhenAWorkerDisconnects() async throws {
        try await exerciseDown(.retainedStatus)
    }

    func testClusterStatusWithholdsWorkerObservationWhenAuthorizationChangesDuringTheRead() async throws {
        try await exerciseDown(.changedStatusAuthorization)
    }

    func testClusterStatusKeepsNewerUnavailabilityAfterAnOlderReplyAndDisconnect() async throws {
        try await exerciseDown(.unavailableStatus)
    }

    func testClusterStatusKeepsLastKnownSampleWhenTheReplySourceIsFenced() async throws {
        try await exerciseDown(.fencedStatusReply)
    }

    func testMixedDownRejectsChangedControlManifestPathBeforeDispatch() async throws {
        try await exerciseDown(.changedControlManifestPath)
    }

    func testDownPreviewTracesTheSameWorkerRefusalOnceAcrossBothLedgers() async throws {
        try await exerciseDown(.staleWorkerPlan)
    }

    private func exerciseDown(_ scenario: Scenario = .down) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-cluster-down-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        try store.migrate()
        let subject = "test-controller"
        let code = CodeIdentity(teamIdentifier: "TESTTEAM01", signingIdentifier: "hostwright-down-fixture",
                                codeDirectoryHash: String(repeating: "a", count: 40), validationMode: .installedRequirement)
        let timestamp = ISO8601DateFormatter().string(from: Date())
        try store.controlIdentities.bootstrap(.init(subjectID: subject, userID: 501, codeIdentity: code,
                                                    declaredBySubjectID: subject, declaredAt: timestamp, updatedAt: timestamp))
        try store.rbac.bootstrapDefaultRolesAndOwner(subjectID: subject, timestamp: timestamp)
        let actor = LocalSubject(identifier: subject, userID: 501, codeIdentityHash: code.codeDirectoryHash)
        let workers = try MeasuredWorkerLink.makeWorkers(controlStore: store, count: 2)
        let authority = workers[0].authority
        let controlPath = scenario == .changedControlManifestPath ? root.appendingPathComponent("hostwright.yaml").path : nil
        let links = DaemonClusterControlLinks()
        let project = try XCTUnwrap(UUID(uuidString: HostwrightResourceUUID.legacy(kind: "project", identifier: "project-cluster-down")))
        let manifestText = """
            version: 3
            project: cluster-down
            services:
              db:
                image: local/db:latest
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
              web:
                image: local/web:latest
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
                dependsOn:
                  db: ready
            """
        let manifest = try ManifestValidator.validated(manifestText)
        let placement = ClusterPlacementMap(projectUUID: project, replicas: [
            .init(serviceName: "web", replicaIndex: 0, nodeUUID: workers[0].workerID, epoch: 1),
            .init(serviceName: "db", replicaIndex: 0, nodeUUID: controlPath == nil ? workers[1].workerID : authority.controlNodeUUID, epoch: 1)
        ])
        let graph = try ClusterReplicaActionGraph(manifest: manifest, placements: placement, controlNodeUUID: authority.controlNodeUUID)
        let schedule = try graph.downReplicaSchedule()
        let inputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: ManifestCanonicalEncoder.encode(manifest),
            canonicalPlacementMapJSON: String(decoding: ControlPlaneCanonicalJSON.encode(placement), as: UTF8.self))
        let previousOperation = UUID()
        let placedNodes = Set(placement.replicas.map(\.nodeUUID))
        let previousSlices = try placedNodes.map {
            try ClusterNodePlanReference(nodeUUID: $0, assignmentGeneration: 1, nodePlanSHA256: String(repeating: "c", count: 64))
        }
        let previousDigest = try ClusterPlanCommitment(nodePlans: previousSlices, crossNodeDependencyEdges: Array(graph.dependencies))
            .clusterPlanSHA256
        try seedCompletedUp(store: store, project: project, operation: previousOperation, inputs: inputs,
                            nodes: placedNodes, authority: authority, controlPath: controlPath, digest: previousDigest)
        if let controlPath {
            let command = DaemonClusterDownCommand(store: store, dispatch: .init(repository: .init(store: store), links: links),
                authorization: nil, controlEnvironment: { _ in preconditionFailure("Teardown must reject the changed path before compiling a slice.") })
            let route = try CLIControlRoute.classify(arguments: ["down", "hostwright.yaml", "--cluster", "--dry-run"])
                .withWorkingDirectory(root.path)
            let caller = ClusterLifecycleCaller(request: .init(requestID: UUID().uuidString.lowercased(), operation: route.operation,
                                                              body: route.requestBody()), actor: actor)
            XCTAssertEqual(try daemonClusterControlManifestPath("hostwright.yaml", caller: caller), controlPath)
            do {
                _ = try await command.run(.init(command: .down, manifestPath: "another.yaml", dryRun: true, cluster: true),
                                          text: manifestText, subject: subject, caller: caller)
                XCTFail("Expected the changed control manifest path to be refused.")
            } catch let error as ClusterAssignmentStateError {
                XCTAssertEqual(error, .staleAssignment)
            }
            XCTAssertNil(try ClusterInitialUpJournal(store: store).loadTeardown(project: project, schedule: schedule, authority: authority))
            return
        }

        struct WorkerEvidence {
            var effects: [Int] = []
            var offered: [UUID: ClusterAssignmentOffer] = [:]
            var requests: [ClusterWorkerPlanSliceRequest] = []
            var dependenciesDelivered = false
            var staleObservation = false
            var wrongReadinessOperation = false
            var changeOperatorGeneration = false
            var changeStatusOperatorGeneration = false
            var retireSourceOnDelivery = false
            var secondWorkerStatus: StatusSample = .current
            var fenceSecondWorkerStatusReply = false
        }
        let observed = Mutex(WorkerEvidence(retireSourceOnDelivery: scenario == .retiredDependency))
        let nativeInstances = [UUID(), UUID()]
        let logRequests = Mutex<[UUID]>([])
        let readAudit = TamperEvidentAuditTrail(store: store, keyStore: InMemoryAuditSigningKeyStore())
        let secondWorkerID = workers[1].workerID
        let statusAudit = ClusterReadAuditHook(trail: readAudit) { event in
            guard event.reasonCode == "cluster.status.observe.observed",
                  event.target == "cluster.node.\(secondWorkerID.uuidString.lowercased())" else { return }
            let fence = observed.withLock { state in
                let fence = state.fenceSecondWorkerStatusReply
                state.fenceSecondWorkerStatusReply = false
                return fence
            }
            if fence { links.link(for: secondWorkerID)?.session.fence() }
        }
        let workerAuditKeys = workers.map { _ in InMemoryAuditSigningKeyStore() }
        func workerAudit(_ index: Int) -> TamperEvidentAuditTrail {
            let workerStore = SQLiteStateStore(path: root.appendingPathComponent("worker-\(index).sqlite").path)
            return TamperEvidentAuditTrail(store: workerStore, keyStore: workerAuditKeys[index])
        }
        func observedRecords(_ trail: TamperEvidentAuditTrail) throws -> [AuditRecord] {
            let export = try trail.exportVerified()
            XCTAssertEqual(try TamperEvidentAuditTrail.verifyExport(export).health, .healthy)
            return try JSONDecoder().decode(AuditExportBundle.self, from: export).records
                .map(\.record).filter { $0.reasonCode == "cluster.status.observe.observed" }
        }
        enum LostReply: Error { case firstWave }
        func withWorker<Result>(
            _ index: Int, body: (ClusterEnrolledHeartbeat.ControlSession) async throws -> Result
        ) async throws -> Result {
            let worker = workers[index]
            let workerStore = SQLiteStateStore(path: root.appendingPathComponent("worker-\(index).sqlite").path)
            try workerStore.migrate()
            try workerStore.withValidatedConnection { connection in
                try connection.run("""
                    INSERT OR IGNORE INTO cluster_membership (
                        singleton, cluster_uuid, node_uuid, control_node_uuid, ca_certificate_sha256, certificate_generation, membership_epoch
                    ) VALUES (1, ?, ?, ?, ?, ?, ?)
                    """, bindings: [authority.clusterUUID, worker.workerID, authority.controlNodeUUID].map { .text($0.uuidString.lowercased()) }
                        + [.text(authority.authoritySHA256), .int64(Int64(authority.authorityGeneration)), .int64(Int64(authority.membershipEpoch))])
            }
            let digest = String(repeating: index == 0 ? "a" : "b", count: 64)
            return try await worker.withSession(workerStore: workerStore, planSlice: { request, _ in
                let down = try XCTUnwrap(request.down)
                XCTAssertEqual(down.previousOperationUUID, previousOperation)
                XCTAssertNil(down.wave)
                if scenario == .staleWorkerPlan, index == 0 {
                    try workerStore.events.recordClusterPlanningRefusal(operation: request.operationUUID,
                        worker: worker.workerID, reason: .staleAssignment)
                    throw ClusterWorkerPlanRefusal(nodeUUID: worker.workerID, reason: .staleAssignment)
                }
                observed.withLock { $0.offered[worker.workerID] = request.offer }
                return digest
            }, executeSlice: { request, confirmation, _, requireLiveSession in
                try requireLiveSession()
                let wave = try XCTUnwrap(request.down?.wave)
                XCTAssertEqual(confirmation, digest)
                XCTAssertEqual(wave, index)
                let target = try XCTUnwrap(schedule.waves[wave].first)
                return try observed.withLock { state in
                    XCTAssertEqual(request.offer, state.offered[worker.workerID])
                    state.requests.append(request)
                    if wave == 1, !state.dependenciesDelivered {
                        return .init(status: .interrupted, operationUUID: request.operationUUID, nodePlanSHA256: confirmation,
                                     waitingPlacementID: target.placementID)
                    }
                    if state.effects.contains(wave) {
                        return .init(status: .alreadySucceeded, operationUUID: request.operationUUID, nodePlanSHA256: confirmation)
                    }
                    state.effects.append(wave)
                    try workerStore.events.appendClusterEvent(.assignmentCompleted,
                        operation: .init(clusterOperationUUID: request.operationUUID), nodeUUID: worker.workerID)
                    if wave == 0 { throw LostReply.firstWave }
                    return .init(status: .succeeded, operationUUID: request.operationUUID, nodePlanSHA256: confirmation)
                }
            }, deliverReadiness: { request, _ in
                XCTAssertEqual(index, 1)
                XCTAssertEqual(request.facts.map(\.target.nodeUUID), [workers[0].workerID])
                XCTAssertEqual(request.facts.map(\.state), [.stopped])
                let retireSource = observed.withLock { state in
                    state.dependenciesDelivered = true
                    let retireSource = state.retireSourceOnDelivery
                    state.retireSourceOnDelivery = false
                    return retireSource
                }
                if retireSource { links.discardAbsent([worker.workerID]) }
            }, collectReadiness: { request, _ in
                let changeGeneration = observed.withLock { state in
                    let change = state.changeOperatorGeneration
                    state.changeOperatorGeneration = false
                    return change
                }
                if changeGeneration {
                    try store.withValidatedConnection {
                        try $0.run("UPDATE peer_identities SET generation = 2 WHERE subject_id = ?", bindings: [.text(subject)])
                    }
                }
                let now = Int64(Date().timeIntervalSince1970 * 1_000)
                return request.targets.map { target in
                    let (stopped, stale, wrongOperation) = observed.withLock {
                        ($0.effects.contains(index), $0.staleObservation, $0.wrongReadinessOperation)
                    }
                    return .init(clusterOperationUUID: wrongOperation ? previousOperation : request.operationUUID, target: target, sequence: 1,
                                 state: stopped ? .stopped : .unavailable, observedAtMilliseconds: stale ? now - 60_000 : now,
                                 resourceUUID: stopped ? target.placementID : nil, restartVerified: nil)
                }
            }, observeReplicas: { request, _ in
                let changeGeneration = observed.withLock { state in
                    let change = state.changeStatusOperatorGeneration
                    state.changeStatusOperatorGeneration = false
                    return change
                }
                if changeGeneration {
                    try store.withValidatedConnection {
                        try $0.run("UPDATE peer_identities SET generation = 2 WHERE subject_id = ?", bindings: [.text(subject)])
                    }
                }
                return request.targets.map { target in
                    guard request.operationUUID == previousOperation else { return .init(target: target, observation: nil) }
                    let sampledAt: Int64
                    switch index == 1 ? observed.withLock({ $0.secondWorkerStatus }) : .current {
                    case .current: sampledAt = Int64(Date().timeIntervalSince1970 * 1_000)
                    case .unavailable(let timestamp): return .init(target: target, observation: nil, unavailableAtMilliseconds: timestamp)
                    case .earlier(let timestamp): sampledAt = timestamp
                    }
                    return .init(target: target, observation: .init(lifecycle: .running, resourceUUID: target.placementID,
                        health: .init(availability: .notConfigured), observedAtMilliseconds: sampledAt, runtimeInstanceUUID: nativeInstances[index]))
                }
            }, readReplicaLogs: { query, _, requireLive in
                try requireLive()
                XCTAssertEqual(query.target.operationUUID, previousOperation)
                XCTAssertEqual(query.target.targetNodeUUID, worker.workerID)
                logRequests.withLock { $0.append(query.target.operationUUID) }
                return .tail(try ClusterReplicaLogTail(lineLimit: query.lineLimit, raw: "web ready\n"))
            }, collectEvents: { request, _, operation in
                XCTAssertEqual(request.targetNodeUUID, worker.workerID)
                return try DaemonClusterRemoteEvents.workerPage(request, store: workerStore, operationUUID: operation)
            }, workerExecutionAudit: workerAudit(index)) { session, _ in
                try links.register(.init(target: .init(nodeUUID: worker.workerID, address: "127.0.0.1:4431",
                    serverSHA256: session.worker.certificateSHA256), authority: authority, session: session),
                    repository: ClusterWorkerRemovalRepository(store: store))
                return try await body(session)
            }
        }

        func environment(_ state: SQLiteStateStore) -> CLIEnvironment {
            let authorization = DaemonClusterInitialUpAuthorization(store: state, rbac: RBACAuthorizationEngine(repository: state.rbac),
                admission: AdmissionPolicyEngine(repository: state.admission))
            let lifecycle = DaemonClusterLifecycleCommand(store: state, links: links, authorization: authorization, auditRecorder: readAudit)
            let status = DaemonClusterProjectStatus(store: state, links: links, auditRecorder: statusAudit)
            let logs = DaemonClusterReplicaLogs(store: state, links: links, authorization: authorization, audit: readAudit)
            var environment = CLIEnvironment.live.authorizingClusterLifecycle(as: subject)
            environment.clusterProjectStatus = { options, caller in
                try await status.run(options, subject: caller.actor.identifier,
                                     authorize: authorization.projectStatusFence(options, caller: caller))
            }
            environment.clusterReplicaLogScope = { try logs.scope($0) }
            environment.readClusterReplicaLogs = { try await logs.read($0, caller: $1) }
            environment.readBoundedTextFile = { _, _ in manifestText }
            environment.runClusterLifecycle = { options, text, subject, _ in
                let caller = try options.confirmationPlanSHA256.map { digest in
                    let route = try CLIControlRoute.classify(arguments: [options.command.rawValue, "cluster-down.yaml", "--cluster", "--confirm-plan", digest,
                                                                         "--timeout", String(options.timeoutSeconds), "--parallelism",
                                                                         String(options.parallelism), "--output", "json"])
                        .withAuthorizationScope(.init(projectIdentifier: project.uuidString.lowercased(), resourceIdentifier: nil))
                    return ClusterLifecycleCaller(request: .init(requestID: project.uuidString.lowercased(), operation: route.operation,
                        timeoutMilliseconds: 30_000, body: route.requestBody()), actor: actor)
                }
                return try await lifecycle.run(options, text: text, subject: subject, caller: caller)
            }
            return environment
        }
        func read(_ arguments: [String], state: SQLiteStateStore, output: CLIOutputFormat = .json) throws -> CLIRunResult {
            let route = try CLIControlRoute.classify(arguments: arguments + ["--cluster", "--project", project.uuidString, "--output", output.rawValue])
            let request = ControlRequestEnvelope(protocolRevision: .current, requestID: UUID().uuidString.lowercased(),
                operation: route.operation, timeoutMilliseconds: 10_000, body: route.requestBody())
            let scoped = environment(state).authorizingClusterLifecycle(as: subject, caller: .init(request: request, actor: actor))
            let prepared = try XCTUnwrap(CLIControlCommandExecutor.prepare(request: request, environment: scoped))
            return try CLIControlResultContract.result(from: CLIControlCommandExecutor.execute(prepared: prepared))
        }
        func projectStatus(_ state: SQLiteStateStore) throws -> [String: Any] {
            let result = try read(["status"], state: state)
            XCTAssertEqual(result.exitCode, 0, result.standardError)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.standardOutput.utf8)) as? [String: Any])
        }
        func requireDownReadScope(_ state: SQLiteStateStore, operation: UUID) throws {
            let status = try projectStatus(state)
            XCTAssertEqual(status["operationKind"] as? String, "down")
            XCTAssertEqual((status["operationUUID"] as? String).flatMap(UUID.init(uuidString:)), operation)
            let replicas = try XCTUnwrap(status["replicas"] as? [[String: Any]])
            XCTAssertEqual(replicas.count, 2)
            XCTAssertTrue(replicas.allSatisfy { $0["observation"] is NSNull })
            let logs = try read(["logs", "web"], state: state)
            XCTAssertNotEqual(logs.exitCode, 0)
            XCTAssertEqual(logs.standardOutput, "")
            XCTAssertEqual(logRequests.withLock { $0 }, [previousOperation])
        }
        let arguments = ["down", "cluster-down.yaml", "--cluster", "--output", "json", "--timeout", "67", "--parallelism", "2"]
        let originalUp = ["up", "cluster-down.yaml", "--cluster", "--confirm-plan", previousDigest,
                          "--timeout", "60", "--parallelism", "1", "--output", "json"]
        try await withWorker(0) { _ in
            try await withWorker(1) { _ in
                let cli = environment(store)
                if scenario == .staleWorkerPlan {
                    for _ in 0..<2 {
                        let result = HostwrightCLI.run(arguments: arguments + ["--dry-run"], environment: cli)
                        XCTAssertNotEqual(result.exitCode, 0)
                        XCTAssertEqual(result.standardOutput, "")
                    }
                    func refusal(_ state: SQLiteStateStore) throws -> ClusterEventPayload {
                        let events = try state.events.loadAll().filter { $0.type == ClusterEventKind.assignmentRefused.rawValue }
                        XCTAssertEqual(events.count, 1)
                        return try XCTUnwrap(events.first.flatMap(ClusterEventPayload.decode))
                    }
                    let control = try refusal(store)
                    let worker = try refusal(SQLiteStateStore(path: root.appendingPathComponent("worker-0.sqlite").path))
                    XCTAssertEqual(control.clusterOperationUUID, worker.clusterOperationUUID)
                    XCTAssertNotEqual(control.clusterOperationUUID, previousOperation)
                    XCTAssertEqual(control.nodeUUID, workers[0].workerID)
                    XCTAssertEqual(worker.nodeUUID, control.nodeUUID)
                    XCTAssertEqual(worker.assignmentRefusal, .staleAssignment)
                    XCTAssertEqual(control.assignmentRefusal, worker.assignmentRefusal)
                    func signedRefusals(_ trail: TamperEvidentAuditTrail) throws -> [AuditRecord] {
                        let export = try trail.exportVerified()
                        XCTAssertEqual(try TamperEvidentAuditTrail.verifyExport(export).health, .healthy)
                        return try JSONDecoder().decode(AuditExportBundle.self, from: export).records
                            .map(\.record).filter { $0.reasonCode == "cluster.planning.down.refused" }
                    }
                    let controllerAudit = try signedRefusals(readAudit)
                    let workerAuditRecords = try signedRefusals(workerAudit(0))
                    XCTAssertEqual(controllerAudit.count, 2)
                    XCTAssertEqual(Set(controllerAudit.compactMap(\.requestID)).count, 2)
                    XCTAssertEqual(controllerAudit.compactMap { $0.operationRef.flatMap(UUID.init(uuidString:)) },
                        [control.clusterOperationUUID, control.clusterOperationUUID])
                    XCTAssertEqual(controllerAudit.map(\.requestID), workerAuditRecords.map(\.requestID))
                    XCTAssertEqual(controllerAudit.map(\.operationRef), workerAuditRecords.map(\.operationRef))
                    XCTAssertEqual(controllerAudit.map(\.payloadDigest), workerAuditRecords.map(\.payloadDigest))
                    XCTAssertTrue(observed.withLock { $0.effects.isEmpty })
                    XCTAssertNil(try ClusterInitialUpJournal(store: store).loadTeardown(project: project, schedule: schedule, authority: authority))
                    return
                }
                let beforeTeardown = HostwrightCLI.run(arguments: originalUp, environment: cli)
                XCTAssertEqual(beforeTeardown.exitCode, 0, beforeTeardown.standardError)
                XCTAssertTrue(beforeTeardown.standardOutput.contains("alreadySucceeded"), beforeTeardown.standardOutput)
                let activeStatus = try projectStatus(store)
                XCTAssertEqual(activeStatus["operationKind"] as? String, "up")
                let activeReplicas = try XCTUnwrap(activeStatus["replicas"] as? [[String: Any]])
                XCTAssertEqual(Set(activeReplicas.compactMap { ($0["observation"] as? [String: Any])?["runtimeInstanceUUID"] as? String }
                    .compactMap(UUID.init(uuidString:))), Set(nativeInstances))
                let controlObservations = try observedRecords(readAudit)
                let workerObservations = try workers.indices.flatMap { try observedRecords(workerAudit($0)) }
                XCTAssertEqual(controlObservations.count, 2)
                XCTAssertEqual(Set(controlObservations.compactMap(\.operationRef)), [previousOperation.uuidString.lowercased()])
                func receipt(_ record: AuditRecord) throws -> [String] {
                    [try XCTUnwrap(record.requestID), try XCTUnwrap(record.operationRef), record.payloadDigest]
                }
                XCTAssertEqual(try Set(controlObservations.map(receipt)), try Set(workerObservations.map(receipt)))
                if scenario == .changedStatusAuthorization {
                    observed.withLock { $0.changeStatusOperatorGeneration = true }
                    let rejected = try read(["status"], state: store)
                    XCTAssertFalse(observed.withLock { $0.changeStatusOperatorGeneration })
                    XCTAssertNotEqual(rejected.exitCode, 0)
                    XCTAssertEqual(rejected.standardOutput, "")
                    XCTAssertEqual(try observedRecords(readAudit).count, controlObservations.count)
                    return
                }
                if scenario == .fencedStatusReply {
                    func replica(_ rows: [[String: Any]]) throws -> [String: Any] {
                        try XCTUnwrap(rows.first { ($0["nodeUUID"] as? String).flatMap(UUID.init(uuidString:)) == secondWorkerID })
                    }
                    let original = try XCTUnwrap(try replica(activeReplicas)["observation"] as? [String: Any])
                    let sampledAt = try XCTUnwrap(original["observedAtMilliseconds"] as? Int64)
                    observed.withLock {
                        $0.secondWorkerStatus = .unavailable(sampledAt + 1)
                        $0.fenceSecondWorkerStatusReply = true
                    }
                    let result = try read(["status"], state: store)
                    XCTAssertFalse(observed.withLock { $0.fenceSecondWorkerStatusReply })
                    XCTAssertEqual(result.exitCode, 0, result.standardError)
                    let reopened = SQLiteStateStore(configuration: store.configuration)
                    let rows = try XCTUnwrap(try projectStatus(reopened)["replicas"] as? [[String: Any]])
                    let retained = try replica(rows)
                    XCTAssertEqual(retained["observationStatus"] as? String, "last-known")
                    let observation = try XCTUnwrap(retained["observation"] as? [String: Any])
                    XCTAssertEqual(observation["observedAtMilliseconds"] as? Int64, sampledAt)
                    return
                }
                if scenario == .unavailableStatus {
                    let node = workers[1].workerID.uuidString.lowercased()
                    func replica(_ rows: [[String: Any]]) throws -> [String: Any] {
                        try XCTUnwrap(rows.first { ($0["nodeUUID"] as? String)?.lowercased() == node })
                    }
                    let original = try XCTUnwrap(try replica(activeReplicas)["observation"] as? [String: Any])
                    let sampledAt = try XCTUnwrap(original["observedAtMilliseconds"] as? Int64)
                    func requireUnavailable(_ state: SQLiteStateStore) throws {
                        let rows = try XCTUnwrap(try projectStatus(state)["replicas"] as? [[String: Any]])
                        let result = try replica(rows)
                        XCTAssertEqual(result["observationStatus"] as? String, "unavailable")
                        XCTAssertTrue(result["observation"] is NSNull)
                    }
                    observed.withLock { $0.secondWorkerStatus = .unavailable(sampledAt + 1) }
                    try requireUnavailable(store)
                    let rendered = try read(["status"], state: store, output: .text)
                    XCTAssertEqual(rendered.exitCode, 0, rendered.standardError)
                    XCTAssertTrue(rendered.standardOutput.contains("Cluster up operation \(previousOperation.uuidString.lowercased())"))
                    let renderedReplica = try XCTUnwrap(rendered.standardOutput.split(separator: "\n").first { $0.contains(node) })
                    XCTAssertTrue(renderedReplica.contains("unavailable (assignment executed)"), String(renderedReplica))
                    observed.withLock { $0.secondWorkerStatus = .earlier(sampledAt) }
                    try requireUnavailable(store)
                    links.discardAbsent([workers[0].workerID])
                    try requireUnavailable(SQLiteStateStore(configuration: store.configuration))
                    return
                }
                if scenario == .retainedStatus {
                    let disconnected = workers[1].workerID
                    func replica(_ replicas: [[String: Any]]) throws -> [String: Any] {
                        try XCTUnwrap(replicas.first { ($0["nodeUUID"] as? String).flatMap(UUID.init(uuidString:)) == disconnected })
                    }
                    let active = try replica(activeReplicas)
                    let original = try XCTUnwrap(active["observation"] as? [String: Any])
                    let milliseconds = try XCTUnwrap(original["observedAtMilliseconds"] as? Int64)
                    XCTAssertEqual(active["observationStatus"] as? String, "observed")
                    links.discardAbsent([workers[0].workerID])
                    let text = try read(["status"], state: store, output: .text)
                    XCTAssertEqual(text.exitCode, 0, text.standardError)
                    let formatter = ISO8601DateFormatter()
                    formatter.formatOptions.insert(.withFractionalSeconds)
                    let originalDate = Date(timeIntervalSince1970: TimeInterval(milliseconds) / 1_000)
                    let row = try XCTUnwrap(text.standardOutput.split(separator: "\n").first { $0.contains(disconnected.uuidString.lowercased()) })
                    XCTAssertTrue(row.contains("running (last known at \(formatter.string(from: originalDate)))"), String(row))
                    let offlineStatus = try projectStatus(store)
                    let offlineReplicas = try XCTUnwrap(offlineStatus["replicas"] as? [[String: Any]])
                    let offline = try replica(offlineReplicas)
                    XCTAssertEqual(offline["observationStatus"] as? String, "last-known")
                    XCTAssertEqual((offline["observation"] as? [String: Any])?["observedAtMilliseconds"] as? Int64, milliseconds)
                    let intact = try XCTUnwrap(offlineReplicas.first { $0["service"] as? String == "web" })
                    _ = try ClusterWorkerRemovalRepository(store: store).revokeWorker(disconnected, authority: authority, operationUUID: UUID())
                    let updatedStatus = try projectStatus(store)
                    let updatedReplicas = try XCTUnwrap(updatedStatus["replicas"] as? [[String: Any]])
                    let revoked = try replica(updatedReplicas)
                    XCTAssertEqual(revoked["observationStatus"] as? String, "unavailable")
                    XCTAssertTrue(revoked["observation"] is NSNull)
                    let surviving = try XCTUnwrap(updatedReplicas.first { $0["service"] as? String == "web" })
                    XCTAssertEqual(surviving["observationStatus"] as? String, "last-known")
                    XCTAssertEqual((surviving["observation"] as? [String: Any])?["observedAtMilliseconds"] as? Int64,
                                   (intact["observation"] as? [String: Any])?["observedAtMilliseconds"] as? Int64)
                    return
                }
                let activeLogs = try read(["logs", "web"], state: store)
                XCTAssertEqual(activeLogs.exitCode, 0, activeLogs.standardError)
                XCTAssertTrue(activeLogs.standardOutput.contains("web ready"))
                let preview = HostwrightCLI.run(arguments: arguments + ["--dry-run"], environment: cli)
                XCTAssertEqual(preview.exitCode, 0, preview.standardError)
                let plan = try JSONDecoder().decode(Output.self, from: Data(preview.standardOutput.utf8))
                XCTAssertEqual(plan.placement, placement)
                XCTAssertEqual(plan.nodePlans?.count, 2)
                XCTAssertEqual(HostwrightCLI.run(arguments: arguments + ["--dry-run"], environment: cli), preview)
                XCTAssertTrue(observed.withLock { $0.effects.isEmpty })
                let confirmed = arguments + ["--confirm-plan", plan.clusterPlanSHA256]
                let partial = HostwrightCLI.run(arguments: confirmed, environment: cli)
                XCTAssertEqual(partial.exitCode, CLIExitCode.partialFailure.rawValue, partial.standardError)
                let receipt = try JSONDecoder().decode(Output.self, from: Data(partial.standardOutput.utf8))
                let retryArguments = try XCTUnwrap(receipt.retryArguments)
                XCTAssertEqual(retryArguments, ["down", "cluster-down.yaml", "--cluster", "--confirm-plan",
                    plan.clusterPlanSHA256, "--timeout", "67", "--parallelism", "2", "--output", "json"])
                XCTAssertEqual(receipt.operationUUID, plan.operationUUID)
                XCTAssertEqual(receipt.nodes?.count, 2)
                XCTAssertTrue(receipt.nodes?.allSatisfy { $0.outcome.status != "executed" } == true)
                XCTAssertEqual(observed.withLock { $0.effects }, [0])
                let reopened = SQLiteStateStore(configuration: store.configuration)
                let journal = ClusterInitialUpJournal(store: reopened)
                func completionEvents() throws -> [ClusterEventPayload] {
                    try reopened.events.loadAll().filter { $0.type == ClusterEventKind.assignmentCompleted.rawValue }
                        .compactMap(ClusterEventPayload.decode).filter { $0.clusterOperationUUID == plan.operationUUID }
                }
                XCTAssertTrue(try completionEvents().isEmpty)
                try requireDownReadScope(reopened, operation: plan.operationUUID)
                let saved = try XCTUnwrap(journal.loadTeardown(project: project, schedule: schedule, authority: authority))
                XCTAssertEqual(saved.nextWave, 0)
                func requireSupersededUpRefusal() {
                    let requests = observed.withLock { $0.requests }
                    let dryRunUp = ["up", "cluster-down.yaml", "--cluster", "--dry-run",
                                    "--timeout", "60", "--parallelism", "1", "--output", "json"]
                    for up in [originalUp, dryRunUp] {
                        let result = HostwrightCLI.run(arguments: up, environment: environment(reopened))
                        XCTAssertNotEqual(result.exitCode, 0)
                        XCTAssertTrue(result.standardError.contains("Down superseded this Up operation"), result.standardError)
                    }
                    XCTAssertEqual(observed.withLock { $0.requests }, requests)
                }
                requireSupersededUpRefusal()
                observed.withLock {
                    $0.wrongReadinessOperation = scenario == .down
                    $0.staleObservation = scenario != .down
                }
                let invalidReadiness = HostwrightCLI.run(arguments: retryArguments, environment: environment(reopened))
                XCTAssertEqual(invalidReadiness.exitCode, CLIExitCode.partialFailure.rawValue, invalidReadiness.standardError)
                XCTAssertEqual(try journal.loadTeardown(project: project, schedule: schedule, authority: authority)?.nextWave, 0)
                observed.withLock {
                    $0.staleObservation = false
                    $0.wrongReadinessOperation = false
                    $0.changeOperatorGeneration = true
                }
                let invalidated = HostwrightCLI.run(arguments: retryArguments, environment: environment(reopened))
                XCTAssertNotEqual(invalidated.exitCode, 0)
                XCTAssertTrue(invalidated.standardError.contains("requires current authorization"), invalidated.standardError)
                XCTAssertEqual(try journal.loadTeardown(project: project, schedule: schedule, authority: authority)?.nextWave, 0)
                XCTAssertEqual(observed.withLock { $0.effects }, [0])
                let retry = HostwrightCLI.run(arguments: retryArguments, environment: environment(reopened))
                if scenario == .retiredDependency {
                    XCTAssertEqual(retry.exitCode, CLIExitCode.partialFailure.rawValue, retry.standardError + retry.standardOutput)
                    XCTAssertEqual(try journal.loadTeardown(project: project, schedule: schedule, authority: authority)?.nextWave, 1)
                    XCTAssertEqual(observed.withLock { $0.effects }, [0])
                    XCTAssertEqual(try completionEvents().map(\.nodeUUID), [workers[0].workerID])
                    let offline = HostwrightCLI.run(arguments: retryArguments, environment: environment(reopened))
                    XCTAssertEqual(offline.exitCode, CLIExitCode.partialFailure.rawValue, offline.standardError)
                    XCTAssertEqual(observed.withLock { $0.effects }, [0])
                    try await withWorker(0) { _ in
                        observed.withLock { $0.staleObservation = true }
                        let stale = HostwrightCLI.run(arguments: retryArguments, environment: environment(reopened))
                        XCTAssertEqual(stale.exitCode, CLIExitCode.partialFailure.rawValue, stale.standardError)
                        XCTAssertEqual(observed.withLock { $0.effects }, [0])
                        observed.withLock { $0.staleObservation = false }
                        let resumed = HostwrightCLI.run(arguments: retryArguments, environment: environment(reopened))
                        XCTAssertEqual(resumed.exitCode, 0, resumed.standardError + resumed.standardOutput)
                        let receipt = try JSONDecoder().decode(Output.self, from: Data(resumed.standardOutput.utf8))
                        XCTAssertEqual(receipt.operationUUID, plan.operationUUID)
                        XCTAssertEqual(receipt.nodes?.map(\.outcome.status), ["executed", "executed"])
                        XCTAssertEqual(observed.withLock { $0.effects }, [0, 1])
                        let events = try completionEvents()
                        XCTAssertEqual(events.count, 2)
                        XCTAssertEqual(Set(events.map(\.nodeUUID)), Set(workers.map(\.workerID)))
                        XCTAssertTrue(events.allSatisfy { $0.assignmentLatencyMilliseconds != nil })
                        try requireDownReadScope(reopened, operation: plan.operationUUID)
                    }
                    return
                }
                XCTAssertEqual(retry.exitCode, 0, retry.standardError + retry.standardOutput)
                let completed = try JSONDecoder().decode(Output.self, from: Data(retry.standardOutput.utf8))
                XCTAssertEqual(completed.operationUUID, plan.operationUUID)
                XCTAssertEqual(completed.nodes?.map(\.outcome.status), ["executed", "executed"])
                XCTAssertEqual(observed.withLock { $0.effects }, [0, 1])
                XCTAssertEqual(observed.withLock { $0.requests.map(\.operationUUID) }, Array(repeating: plan.operationUUID, count: 6))
                XCTAssertEqual(try journal.loadTeardown(project: project, schedule: schedule, authority: authority)?.nextWave, 2)
                let events = try completionEvents()
                XCTAssertEqual(events.count, 2)
                XCTAssertEqual(Set(events.map(\.nodeUUID)), Set(workers.map(\.workerID)))
                XCTAssertTrue(events.allSatisfy { $0.assignmentLatencyMilliseconds != nil })
                XCTAssertEqual(HostwrightCLI.run(arguments: retryArguments, environment: environment(reopened)).exitCode, 0)
                XCTAssertEqual(try completionEvents().count, 2)
                func auditRecords(_ trail: TamperEvidentAuditTrail, reason: String) throws -> [AuditRecord] {
                    let export = try trail.exportVerified()
                    XCTAssertEqual(try TamperEvidentAuditTrail.verifyExport(export).health, .healthy)
                    return try JSONDecoder().decode(AuditExportBundle.self, from: export).records.map(\.record)
                        .filter { $0.reasonCode == reason }
                }
                let issued = try auditRecords(readAudit, reason: "cluster.assignment.down.issued")
                let accepted = try workers.indices.flatMap { try auditRecords(workerAudit($0), reason: "cluster.assignment.down.accepted") }
                XCTAssertEqual(Set(issued.compactMap(\.requestID)).count, 6)
                XCTAssertEqual(Set(issued.compactMap(\.requestID)),
                    observed.withLock { Set($0.requests.map { $0.requestUUID.uuidString.lowercased() }) })
                XCTAssertEqual(Set(issued.compactMap(\.operationRef)), [plan.operationUUID.uuidString.lowercased()])
                XCTAssertEqual(Dictionary(uniqueKeysWithValues: issued.compactMap { record in record.requestID.map { ($0, record.payloadDigest) } }),
                    Dictionary(uniqueKeysWithValues: accepted.compactMap { record in record.requestID.map { ($0, record.payloadDigest) } }))
                for command in ["collect", "deliver"] {
                    let started = try auditRecords(readAudit, reason: "cluster.readiness.\(command).issued")
                        .sorted { ($0.requestID ?? "") < ($1.requestID ?? "") }
                    let received = try workers.indices.flatMap {
                        try auditRecords(workerAudit($0), reason: "cluster.readiness.\(command).accepted")
                    }.sorted { ($0.requestID ?? "") < ($1.requestID ?? "") }
                    XCTAssertFalse(started.isEmpty)
                    XCTAssertEqual(Set(started.compactMap(\.requestID)).count, started.count)
                    XCTAssertEqual(Set(started.map(\.subjectID)), [authority.controlNodeUUID.uuidString.lowercased()])
                    XCTAssertEqual(started.map(\.subjectID), received.map(\.subjectID))
                    XCTAssertEqual(started.compactMap(\.requestID), received.compactMap(\.requestID))
                    XCTAssertEqual(started.map(\.payloadDigest), received.map(\.payloadDigest))
                    XCTAssertEqual(started.map(\.target), received.map(\.target))
                    XCTAssertEqual(started.map(\.planRef), received.map(\.planRef))
                    XCTAssertEqual(Set(started.compactMap(\.operationRef)), [plan.operationUUID.uuidString.lowercased()])
                    XCTAssertEqual(started.map(\.operationRef), received.map(\.operationRef))
                }
                let controllerUnconfirmed = try auditRecords(readAudit, reason: "cluster.readiness.collect.unconfirmed")
                let workerUnconfirmed = try auditRecords(workerAudit(0), reason: "cluster.readiness.collect.unconfirmed")
                XCTAssertEqual(controllerUnconfirmed.count, 1)
                XCTAssertEqual(workerUnconfirmed.count, 1)
                XCTAssertEqual(controllerUnconfirmed.map(\.requestID), workerUnconfirmed.map(\.requestID))
                try requireDownReadScope(reopened, operation: plan.operationUUID)
                let collector = DaemonClusterRemoteEvents(store: reopened, links: links)
                let activeLinks = links.snapshot()
                XCTAssertEqual(Set(activeLinks.map(\.target.nodeUUID)), Set(workers.map(\.workerID)))
                for link in activeLinks { try await collector.collect(link) }

                let eventStore = SQLiteStateStore(configuration: reopened.configuration)
                let recoveredCollector = DaemonClusterRemoteEvents(store: eventStore, links: links)
                let eventAuthorization = DaemonClusterInitialUpAuthorization(
                    store: eventStore, rbac: RBACAuthorizationEngine(repository: eventStore.rbac),
                    admission: AdmissionPolicyEngine(repository: eventStore.admission)
                )
                var eventEnvironment = environment(eventStore)
                _ = HostwrightDaemonControlService.configureClusterControl(role: .control, store: eventStore, clusterKeychain: nil,
                    links: links, authorization: eventAuthorization, environment: &eventEnvironment)
                func workerEventPage(node: UUID, after cursor: String? = nil) throws -> [String: Any] {
                    let worker = node.uuidString.lowercased()
                    let arguments = ["cluster", "events", "--node", worker, "--output", "json", "--limit", "8"]
                        + (cursor.map { ["--cursor", $0] } ?? [])
                    let route = try CLIControlRoute.classify(arguments: arguments)
                        .withAuthorizationScope(.init(projectIdentifier: nil, resourceIdentifier: worker))
                    let request = ControlRequestEnvelope(protocolRevision: .current, requestID: UUID().uuidString.lowercased(),
                        operation: route.operation, timeoutMilliseconds: 10_000, body: route.requestBody())
                    let scoped = eventEnvironment.authorizingClusterLifecycle(as: subject, caller: .init(request: request, actor: actor))
                    let prepared = try XCTUnwrap(CLIControlCommandExecutor.prepare(request: request, environment: scoped))
                    let result = try CLIControlResultContract.result(from: CLIControlCommandExecutor.execute(prepared: prepared))
                    XCTAssertEqual(result.exitCode, 0, result.standardError)
                    return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.standardOutput.utf8)) as? [String: Any])
                }
                for link in activeLinks {
                    let node = link.target.nodeUUID
                    try await recoveredCollector.collect(link)
                    let page = try workerEventPage(node: node)
                    let entries = try XCTUnwrap(page["events"] as? [[String: Any]])
                    XCTAssertEqual(page["nodeUUID"] as? String, node.uuidString.lowercased())
                    XCTAssertEqual(entries.filter { $0["type"] as? String == ClusterEventKind.assignmentCompleted.rawValue }
                        .compactMap { $0["clusterOperationUUID"] as? String }, [plan.operationUUID.uuidString.lowercased()])
                    let cursor = try XCTUnwrap(page["nextCursor"] as? String)
                    let next = try workerEventPage(node: node, after: cursor)
                    XCTAssertTrue(try XCTUnwrap(next["events"] as? [[String: Any]]).isEmpty)
                }
                requireSupersededUpRefusal()
            }
        }
    }

    private struct Output: Decodable {
        struct Node: Decodable {
            struct Outcome: Decodable { let status: String }
            let outcome: Outcome
        }
        let clusterPlanSHA256: String
        let operationUUID: UUID
        let placement: ClusterPlacementMap?
        let nodePlans: [ClusterNodePlanReference]?
        let nodes: [Node]?
        let retryArguments: [String]?
    }

    private func seedCompletedUp(
        store: SQLiteStateStore, project: UUID, operation: UUID, inputs: ClusterAssignmentRecoveryInputs,
        nodes: Set<UUID>, authority: ClusterWorkerRemovalAuthority, controlPath: String?, digest: String
    ) throws {
        let options = ClusterInitialUpJournal.Options(authority: authority, subject: "test-controller", timeoutSeconds: 60,
            parallelism: 1, controlManifestPath: controlPath)
        let outcomes = Dictionary(uniqueKeysWithValues: nodes.map {
            ($0.uuidString.lowercased(), ClusterInitialUpJournal.Outcome(status: .executed, result: "succeeded"))
        })
        let projectKey = SQLiteValue.text(project.uuidString.lowercased())
        let operationKey = SQLiteValue.text(operation.uuidString.lowercased())
        try store.withValidatedConnection { connection in
            try connection.transaction {
                try connection.run("""
                    INSERT INTO cluster_operation_groups (cluster_operation_uuid, project_uuid, cluster_plan_sha256, direction, lifecycle_command,
                        canonical_manifest, placement_map_json, execution_options_json, node_outcomes_json) VALUES (?, ?, ?, 'start', 'up', ?, ?, ?, ?)
                    """, bindings: [operationKey, projectKey, .text(digest), .text(inputs.canonicalManifest), .text(inputs.canonicalPlacementMapJSON),
                        .text(String(decoding: try ControlPlaneCanonicalJSON.encode(options), as: UTF8.self)),
                        .text(String(decoding: try ControlPlaneCanonicalJSON.encode(outcomes), as: UTF8.self))])
                for node in nodes {
                    try connection.run("""
                        INSERT INTO cluster_assignments (assignment_uuid, cluster_operation_uuid, project_uuid, node_uuid, generation, fencing_token,
                            slice_sha256, manifest_sha256, node_plan_sha256, state) VALUES (?, ?, ?, ?, 1, ?, ?, ?, ?, 'executed')
                        """, bindings: [.text(UUID().uuidString.lowercased()), operationKey, projectKey, .text(node.uuidString.lowercased()),
                            .text(UUID().uuidString.lowercased()), .text(inputs.placementMapSHA256), .text(inputs.manifestSHA256),
                            .text(String(repeating: "c", count: 64))])
                }
            }
        }
    }
}
