import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightCommandTransport
import HostwrightControlPlane
import HostwrightCore
import HostwrightManifest
import HostwrightPolicy
import HostwrightReconciler
@testable import HostwrightState
import Synchronization
import XCTest
@testable import HostwrightDaemon

final class DaemonClusterDownTests: XCTestCase {
    func testConfirmedDownResumesAReopenedControllerAfterTheFirstWorkerLosesItsReply() async throws {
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
            .init(serviceName: "db", replicaIndex: 0, nodeUUID: workers[1].workerID, epoch: 1)
        ])
        let schedule = try ClusterReplicaActionGraph(manifest: manifest, placements: placement, controlNodeUUID: authority.controlNodeUUID)
            .downReplicaSchedule()
        let inputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: ManifestCanonicalEncoder.encode(manifest),
            canonicalPlacementMapJSON: String(decoding: ControlPlaneCanonicalJSON.encode(placement), as: UTF8.self))
        let previousOperation = UUID()
        try seedCompletedUp(store: store, project: project, operation: previousOperation, inputs: inputs, workers: workers)

        struct WorkerEvidence {
            var effects: [Int] = []
            var offered: [UUID: ClusterAssignmentOffer] = [:]
            var requests: [ClusterWorkerPlanSliceRequest] = []
            var dependenciesDelivered = false
            var staleObservation = false
        }
        let observed = Mutex(WorkerEvidence())
        enum LostReply: Error { case firstWave }
        func withWorker<Result>(
            _ index: Int, body: (ClusterEnrolledHeartbeat.ControlSession) async throws -> Result
        ) async throws -> Result {
            let worker = workers[index]
            let workerStore = SQLiteStateStore(path: root.appendingPathComponent("worker-\(index).sqlite").path)
            try workerStore.migrate()
            let digest = String(repeating: index == 0 ? "a" : "b", count: 64)
            return try await worker.withSession(workerStore: workerStore, planSlice: { request, _ in
                let down = try XCTUnwrap(request.down)
                XCTAssertEqual(down.previousOperationUUID, previousOperation)
                XCTAssertNil(down.wave)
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
                    if wave == 0 { throw LostReply.firstWave }
                    return .init(status: .succeeded, operationUUID: request.operationUUID, nodePlanSHA256: confirmation)
                }
            }, deliverReadiness: { request, _ in
                XCTAssertEqual(index, 1)
                XCTAssertEqual(request.facts.map(\.target.nodeUUID), [workers[0].workerID])
                XCTAssertEqual(request.facts.map(\.state), [.stopped])
                observed.withLock { $0.dependenciesDelivered = true }
            }, collectReadiness: { request, _ in
                let now = Int64(Date().timeIntervalSince1970 * 1_000)
                return request.targets.map { target in
                    let (stopped, stale) = observed.withLock { ($0.effects.contains(index), $0.staleObservation) }
                    return .init(clusterOperationUUID: request.operationUUID, target: target, sequence: 1,
                                 state: stopped ? .stopped : .unavailable, observedAtMilliseconds: stale ? now - 60_000 : now,
                                 resourceUUID: stopped ? target.placementID : nil, restartVerified: nil)
                }
            }) { session, _ in
                try links.register(.init(target: .init(nodeUUID: worker.workerID, address: "127.0.0.1:4431",
                    serverSHA256: session.worker.certificateSHA256), authority: authority, session: session),
                    repository: ClusterWorkerRemovalRepository(store: store))
                return try await body(session)
            }
        }

        func environment(_ state: SQLiteStateStore) -> CLIEnvironment {
            let lifecycle = DaemonClusterLifecycleCommand(store: state, links: links, authorization: .init(
                store: state, rbac: RBACAuthorizationEngine(repository: state.rbac), admission: AdmissionPolicyEngine(repository: state.admission)
            ))
            var environment = CLIEnvironment.live.authorizingClusterLifecycle(as: subject)
            environment.readBoundedTextFile = { _, _ in manifestText }
            environment.runClusterLifecycle = { options, text, subject, _ in
                let caller = try options.confirmationPlanSHA256.map { digest in
                    let route = try CLIControlRoute.classify(arguments: ["down", "cluster-down.yaml", "--cluster", "--confirm-plan", digest,
                                                                         "--output", "json"])
                        .withAuthorizationScope(.init(projectIdentifier: project.uuidString.lowercased(), resourceIdentifier: nil))
                    return ClusterLifecycleCaller(request: .init(requestID: project.uuidString.lowercased(), operation: route.operation,
                        timeoutMilliseconds: 30_000, body: route.requestBody()), actor: actor)
                }
                return try await lifecycle.run(options, text: text, subject: subject, caller: caller)
            }
            return environment
        }
        let arguments = ["down", "cluster-down.yaml", "--cluster", "--output", "json"]
        try await withWorker(0) { _ in
            try await withWorker(1) { _ in
                let cli = environment(store)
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
                XCTAssertEqual(observed.withLock { $0.effects }, [0])
                let reopened = SQLiteStateStore(configuration: store.configuration)
                let journal = ClusterInitialUpJournal(store: reopened)
                let saved = try XCTUnwrap(journal.loadTeardown(project: project, schedule: schedule, authority: authority))
                XCTAssertEqual(saved.nextWave, 0)
                observed.withLock { $0.staleObservation = true }
                let stale = HostwrightCLI.run(arguments: confirmed, environment: environment(reopened))
                XCTAssertEqual(stale.exitCode, CLIExitCode.partialFailure.rawValue, stale.standardError)
                XCTAssertEqual(try journal.loadTeardown(project: project, schedule: schedule, authority: authority)?.nextWave, 0)
                observed.withLock { $0.staleObservation = false }
                let retry = HostwrightCLI.run(arguments: confirmed, environment: environment(reopened))
                XCTAssertEqual(retry.exitCode, 0, retry.standardError + retry.standardOutput)
                let completed = try JSONDecoder().decode(Output.self, from: Data(retry.standardOutput.utf8))
                XCTAssertEqual(completed.operationUUID, plan.operationUUID)
                XCTAssertEqual(completed.nodes?.map(\.outcome.status), ["executed", "executed"])
                XCTAssertEqual(observed.withLock { $0.effects }, [0, 1])
                XCTAssertEqual(observed.withLock { $0.requests.map(\.operationUUID) }, Array(repeating: plan.operationUUID, count: 5))
                XCTAssertEqual(try journal.loadTeardown(project: project, schedule: schedule, authority: authority)?.nextWave, 2)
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
    }

    private func seedCompletedUp(
        store: SQLiteStateStore, project: UUID, operation: UUID, inputs: ClusterAssignmentRecoveryInputs, workers: [MeasuredWorkerLink]
    ) throws {
        let authority = try XCTUnwrap(workers.first?.authority)
        let options = ClusterInitialUpJournal.Options(authority: authority, subject: "test-controller", timeoutSeconds: 60, parallelism: 1)
        let outcomes = Dictionary(uniqueKeysWithValues: workers.map {
            ($0.workerID.uuidString.lowercased(), ClusterInitialUpJournal.Outcome(status: .executed))
        })
        let digest = String(repeating: "c", count: 64)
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
                for worker in workers {
                    try connection.run("""
                        INSERT INTO cluster_assignments (assignment_uuid, cluster_operation_uuid, project_uuid, node_uuid, generation, fencing_token,
                            slice_sha256, manifest_sha256, node_plan_sha256, state) VALUES (?, ?, ?, ?, 1, ?, ?, ?, ?, 'executed')
                        """, bindings: [.text(UUID().uuidString.lowercased()), operationKey, projectKey, .text(worker.workerID.uuidString.lowercased()),
                            .text(UUID().uuidString.lowercased()), .text(inputs.placementMapSHA256), .text(inputs.manifestSHA256), .text(digest)])
                }
            }
        }
    }
}
