import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightCore
import HostwrightHealth
import HostwrightObservability
import HostwrightReconciler
import HostwrightScheduler
@testable import HostwrightState
import Synchronization
import XCTest
@testable import HostwrightDaemon

final class DaemonClusterReplanTests: XCTestCase {
    func testPreEffectRefusalInvalidatesOldPreviewAndShowsOnlyOneAlternate() async throws {
        try await exerciseReplan(pinnedVolume: false)
    }

    func testWorkerRefusalDoesNotMoveAPreboundNamedVolume() async throws {
        try await exerciseReplan(pinnedVolume: true)
    }

    private func exerciseReplan(pinnedVolume: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-cluster-replan-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        try store.migrate()
        let workers = try MeasuredWorkerLink.makeWorkers(controlStore: store, count: 2)
        let links = DaemonClusterControlLinks()
        let roster = ClusterNodeRepository(store: store)
        let membership = ClusterWorkerRemovalRepository(store: store)
        let controlAudit = TamperEvidentAuditTrail(store: store, keyStore: InMemoryAuditSigningKeyStore())
        let workerKeys = workers.map { _ in InMemoryAuditSigningKeyStore() }
        let lifecycle = DaemonClusterLifecycleCommand(store: store, links: links, auditRecorder: controlAudit)
        let project = try XCTUnwrap(UUID(uuidString: HostwrightResourceUUID.legacy(kind: "project", identifier: "project-replan")))
        let rejected = Mutex<Set<UUID>>([])
        let previews = Mutex<[UUID]>([])
        let executions = Mutex<[UUID]>([])
        let volumes = pinnedVolume ? "volumes:\n  data: {capacity: 1MiB}" : ""
        let mount = pinnedVolume ? "volumes: [\"data:/data\"]" : ""
        let manifest = """
            version: 3
            project: replan
            \(volumes)
            services:
              web:
                image: local/web:latest
                \(mount)
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
            """
        func useWorker(_ index: Int, body: () async throws -> Void) async throws {
            let worker = workers[index]
            let workerStore = SQLiteStateStore(path: root.appendingPathComponent("worker-\(index).sqlite").path)
            try workerStore.migrate()
            let workerAudit = TamperEvidentAuditTrail(store: workerStore, keyStore: workerKeys[index])
            let digest = String(repeating: index == 0 ? "a" : "b", count: 64)
            try await worker.withSession(workerStore: workerStore, planSlice: { request, _ in
                previews.withLock { $0.append(request.targetNodeUUID) }
                if rejected.withLock({ $0.contains(request.targetNodeUUID) }) {
                    throw ClusterWorkerPlanRefusal(nodeUUID: request.targetNodeUUID, reason: .imageUnavailable)
                }
                return digest
            }, executeSlice: { request, confirmation, _, _ in
                executions.withLock { $0.append(request.targetNodeUUID) }
                return .init(status: .succeeded, operationUUID: request.operationUUID, nodePlanSHA256: confirmation)
            }, pressureProbe: ReplanPressure(), workerExecutionAudit: workerAudit) { session, timeout in
                let measured = try await session.readCompatibleCapacity(timeout: timeout)
                let capacity = try SchedulerNodeCapacitySnapshot(nodeID: worker.workerID,
                    capacity: ResourceVector(["cpu": 2, "memory": 1_073_741_824]),
                    generation: measured.capacity.generation, observedAt: measured.capacity.observedAt)
                try roster.recordWorkerReport(ClusterNodeCapacityReport(capacity: capacity, pressure: measured.pressure,
                    productVersion: measured.productVersion), authenticatedWorker: .init(
                        clusterUUID: worker.authority.clusterUUID, nodeUUID: worker.workerID,
                        certificateGeneration: worker.authority.authorityGeneration,
                        authoritySHA256: session.worker.authorityCertificateSHA256, presentedLeaf: .server(session.worker.certificateSHA256)
                    ), authority: worker.authority)
                try links.register(.init(target: .init(nodeUUID: worker.workerID, address: "127.0.0.1:4431",
                    serverSHA256: session.worker.certificateSHA256), authority: worker.authority, session: session), repository: membership)
                try await body()
            }
        }
        func run(_ digest: String? = nil) async throws -> CLIRunResult {
            try await lifecycle.run(.init(command: .up, manifestPath: "replan.yaml", confirmationPlanSHA256: digest,
                dryRun: digest == nil, cluster: true, output: .json), text: manifest, subject: "replan-fixture")
        }
        func preview() async throws -> Preview {
            let result = try await run()
            XCTAssertEqual(result.exitCode, 0, result.standardError)
            return try JSONDecoder().decode(Preview.self, from: Data(result.standardOutput.utf8))
        }

        try await useWorker(0) {
            try await useWorker(1) {
                if pinnedVolume {
                    let owner = workers[0].workerID
                    let projectID = "project-replan"
                    try store.withValidatedConnection { connection in
                        try connection.transaction {
                            try ClusterVolumeTopologyRepository.bind(
                                ["data": owner], projectUUID: project, localProjectID: projectID, on: connection
                            )
                        }
                    }
                    let original = try await preview()
                    XCTAssertEqual(original.placement.replicas.map(\.nodeUUID), [owner])
                    rejected.withLock { $0 = [owner] }
                    previews.withLock { $0.removeAll() }
                    do {
                        _ = try await preview()
                        XCTFail("A worker refusal must not move its named volume to the other worker.")
                    } catch let error as HostwrightDiagnostic {
                        XCTAssertEqual(error.code, .daemonUnavailable)
                        XCTAssertTrue(error.message.contains(owner.uuidString.lowercased()))
                        XCTAssertTrue(error.message.contains("No alternate placement"))
                    }
                    XCTAssertEqual(previews.withLock { $0 }, [owner])
                    do {
                        _ = try await run(original.clusterPlanSHA256)
                        XCTFail("The original preview must be invalidated even when no alternate is possible.")
                    } catch let error as ClusterPlanCommitmentError {
                        XCTAssertEqual(error, .confirmationMismatch)
                    }
                    XCTAssertNil(try ClusterInitialUpJournal(store: store).load(project: project))
                    XCTAssertTrue(executions.withLock { $0.isEmpty })
                    XCTAssertEqual(try ClusterVolumeTopologyRepository(store: store).owners(
                        projectUUID: project, localProjectID: projectID, volumes: ["data"]
                    ), ["data": owner])
                    return
                }
                let original = try await preview()
                let first = try XCTUnwrap(original.placement.replicas.first?.nodeUUID)
                let second = try XCTUnwrap(workers.first { $0.workerID != first }?.workerID)
                rejected.withLock { $0 = [first, second] }
                previews.withLock { $0.removeAll() }
                do {
                    _ = try await preview()
                    XCTFail("The controller made a plan after both workers refused.")
                } catch let error as HostwrightDiagnostic {
                    XCTAssertEqual(error.code, .daemonUnavailable)
                    XCTAssertTrue(error.message.contains(first.uuidString.lowercased()))
                    XCTAssertTrue(error.message.contains(second.uuidString.lowercased()))
                }
                XCTAssertEqual(previews.withLock { $0 }, [first, second])
                rejected.withLock { $0 = [first] }
                previews.withLock { $0.removeAll() }
                let revised = try await preview()
                XCTAssertEqual(previews.withLock { $0 }, [first, second])
                XCTAssertEqual(revised.replannedFrom?.nodeUUID, first)
                XCTAssertEqual(revised.replannedFrom?.reason, .imageUnavailable)
                let refusals = try store.events.loadAll().filter { $0.type == ClusterEventKind.assignmentRefused.rawValue }
                    .compactMap(ClusterEventPayload.decode)
                XCTAssertEqual(refusals.count, 2)
                XCTAssertEqual(refusals.filter { $0.clusterOperationUUID == original.operationUUID }.map(\.nodeUUID), [first])
                XCTAssertEqual(refusals.filter { $0.clusterOperationUUID == revised.operationUUID }.map(\.nodeUUID), [second])
                XCTAssertTrue(refusals.allSatisfy { $0.assignmentRefusal == .imageUnavailable })
                XCTAssertEqual(revised.placement.replicas.map(\.nodeUUID), [second])
                XCTAssertNotEqual(revised.clusterPlanSHA256, original.clusterPlanSHA256)
                do {
                    _ = try await run(original.clusterPlanSHA256)
                    XCTFail("A preview naming the worker that refused must not be confirmable.")
                } catch let error as ClusterPlanCommitmentError {
                    XCTAssertEqual(error, .confirmationMismatch)
                }
                XCTAssertTrue(executions.withLock { $0.isEmpty })
                XCTAssertNil(try ClusterInitialUpJournal(store: store).load(project: project))
                let executed = try await run(revised.clusterPlanSHA256)
                XCTAssertEqual(executed.exitCode, 0, executed.standardError)
                XCTAssertEqual(executions.withLock { $0 }, [second])
                let settled = try store.events.loadAll().filter {
                    ClusterEventPayload.decode($0)?.clusterOperationUUID == revised.operationUUID
                }
                XCTAssertEqual(settled.filter { $0.type == ClusterEventKind.placementDecided.rawValue }
                    .compactMap(ClusterEventPayload.decode).map(\.nodeUUID), [workers[0].authority.controlNodeUUID])
                XCTAssertEqual(settled.filter { $0.type == ClusterEventKind.assignmentPlanned.rawValue }
                    .compactMap(ClusterEventPayload.decode).map(\.nodeUUID), [second])
                XCTAssertEqual(settled.filter { $0.type == ClusterEventKind.assignmentCompleted.rawValue }
                    .compactMap(ClusterEventPayload.decode).map(\.nodeUUID), [second])
            }
        }
        func outcomes(_ audit: TamperEvidentAuditTrail) throws -> [String] {
            let data = try audit.exportVerified()
            XCTAssertEqual(try TamperEvidentAuditTrail.verifyExport(data).health, .healthy)
            return try JSONDecoder().decode(AuditExportBundle.self, from: data).records.map(\.record)
                .filter { $0.outcome == "planned" || $0.outcome == "refused" }
                .map { [$0.outcome, $0.requestID ?? "", $0.operationRef ?? "", $0.payloadDigest].joined(separator: "|") }
        }
        let controllerOutcomes = try outcomes(controlAudit)
        let workerOutcomes = try workers.indices.flatMap { index in
            let workerStore = SQLiteStateStore(path: root.appendingPathComponent("worker-\(index).sqlite").path)
            return try outcomes(TamperEvidentAuditTrail(store: workerStore, keyStore: workerKeys[index]))
        }
        XCTAssertTrue(controllerOutcomes.contains { $0.hasPrefix("refused|") })
        XCTAssertTrue(controllerOutcomes.contains { $0.hasPrefix("planned|") })
        XCTAssertEqual(controllerOutcomes.sorted(), workerOutcomes.sorted())
    }

    private struct Preview: Decodable {
        struct Refusal: Decodable {
            let nodeUUID: UUID
            let reason: ClusterAssignmentRefusalReason
        }
        let operationUUID: UUID
        let clusterPlanSHA256: String
        let placement: ClusterPlacementMap
        let replannedFrom: Refusal?
    }

    private struct ReplanPressure: HostPressureProbe {
        func sample(at observationTime: Date) -> HostPressureSample { HostPressureSample(observedAt: observationTime) }
    }
}
