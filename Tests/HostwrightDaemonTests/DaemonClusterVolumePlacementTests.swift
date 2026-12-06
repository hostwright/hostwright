import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightCore
import HostwrightHealth
import HostwrightManifest
import HostwrightReconciler
import HostwrightScheduler
@testable import HostwrightState
import Synchronization
import XCTest
@testable import HostwrightDaemon

final class DaemonClusterVolumePlacementTests: XCTestCase {
    func testConfirmedUpBindsCoLocatedVolumesAndRollsBackAStalePreview() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-cluster-volume-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        try store.migrate()
        let workers = try MeasuredWorkerLink.makeWorkers(controlStore: store, count: 2)
        let links = DaemonClusterControlLinks()
        let membership = ClusterWorkerRemovalRepository(store: store)
        let roster = ClusterNodeRepository(store: store)
        let topology = ClusterVolumeTopologyRepository(store: store)
        let lifecycle = DaemonClusterLifecycleCommand(store: store, links: links)
        let projectID = "project-volume-placement"
        let project = try XCTUnwrap(UUID(uuidString: HostwrightResourceUUID.legacy(kind: "project", identifier: projectID)))
        let mutations = Mutex<[UUID]>([])
        let manifest = """
            version: 3
            project: volume-placement
            volumes:
              cache: {capacity: 1MiB}
              shared: {capacity: 1MiB}
            services:
              db:
                image: local/db:latest
                volumes: ["shared:/db"]
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
              web:
                image: local/web:latest
                volumes: ["shared:/data", "cache:/cache"]
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
            """
        func withWorker(_ index: Int, body: () async throws -> Void) async throws {
            let worker = workers[index]
            let workerStore = SQLiteStateStore(path: root.appendingPathComponent("worker-\(index).sqlite").path)
            try workerStore.migrate()
            let digest = String(repeating: index == 0 ? "a" : "b", count: 64)
            try await worker.withSession(workerStore: workerStore, planSlice: { _, _ in digest },
                executeSlice: { request, confirmation, _, _ in
                    mutations.withLock { $0.append(worker.workerID) }
                    return .init(status: .succeeded, operationUUID: request.operationUUID, nodePlanSHA256: confirmation)
                }, pressureProbe: NominalVolumePressure()) { session, timeout in
                let measured = try await session.readCompatibleCapacity(timeout: timeout)
                let snapshot = try SchedulerNodeCapacitySnapshot(nodeID: worker.workerID,
                    capacity: ResourceVector(["cpu": 4, "memory": 2_147_483_648]),
                    generation: measured.capacity.generation, observedAt: measured.capacity.observedAt)
                try roster.recordWorkerReport(ClusterNodeCapacityReport(capacity: snapshot, pressure: measured.pressure,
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
            try await lifecycle.run(.init(command: .up, manifestPath: "volume-placement.yaml", confirmationPlanSHA256: digest,
                dryRun: digest == nil, cluster: true, output: .json), text: manifest, subject: "fixture-volume-owner")
        }
        try await withWorker(0) {
            try await withWorker(1) {
                let preview = try await run()
                XCTAssertEqual(preview.exitCode, 0, preview.standardError)
                let original = try JSONDecoder().decode(Preview.self, from: Data(preview.standardOutput.utf8))
                let originallySelected = try XCTUnwrap(original.placement.replicas.first?.nodeUUID)
                let owner = try XCTUnwrap(workers.first { $0.workerID != originallySelected }?.workerID)
                XCTAssertEqual(Set(original.placement.replicas.map(\.nodeUUID)), [originallySelected])
                try store.withValidatedConnection { connection in
                    try connection.transaction {
                        try ClusterVolumeTopologyRepository.bind(["shared": owner], projectUUID: project, localProjectID: projectID, on: connection)
                    }
                }
                do {
                    _ = try await run(original.clusterPlanSHA256)
                    XCTFail("The stale preview must refuse the changed binding.")
                } catch let error as HostwrightDiagnostic {
                    XCTAssertEqual(error.code, .daemonConflict)
                    XCTAssertTrue(error.message.contains("changed ownership"))
                }
                XCTAssertNil(try ClusterInitialUpJournal(store: store).load(project: project))
                XCTAssertEqual(try topology.owners(projectUUID: project, localProjectID: projectID, volumes: ["cache", "shared"]), ["shared": owner])
                XCTAssertTrue(mutations.withLock { $0.isEmpty })

                let advisor = ClusterPlacementAdvisor(store: store)
                let explanation = try advisor.explain(manifest: ManifestValidator.validated(manifest),
                    subjectID: "fixture-volume-owner", provider: .appleContainerCLI, runtime: "1.0.0", now: Date())
                XCTAssertEqual(explanation.decision.workloadDecisions.compactMap(\.chosenNodeID), [owner, owner])
                XCTAssertTrue(explanation.decision.workloadDecisions.allSatisfy {
                    $0.filterFailures.contains { $0.nodeID == originallySelected }
                })

                let conflictManifest = manifest.replacingOccurrences(of: "project: volume-placement", with: "project: volume-conflict")
                let conflictID = "project-volume-conflict"
                let conflict = try XCTUnwrap(UUID(uuidString: HostwrightResourceUUID.legacy(kind: "project", identifier: conflictID)))
                try store.withValidatedConnection { connection in
                    try connection.transaction {
                        try ClusterVolumeTopologyRepository.bind(["shared": owner, "cache": originallySelected],
                            projectUUID: conflict, localProjectID: conflictID, on: connection)
                    }
                }
                var environment = CLIEnvironment.live.authorizingClusterLifecycle(as: "fixture-volume-owner")
                environment.readBoundedTextFile = { _, _ in conflictManifest }
                environment.runClusterLifecycle = { options, text, owner, _ in
                    try await lifecycle.run(options, text: text, subject: owner)
                }
                environment.lifecycleScheduler = LocalLifecycleScheduler.context(
                    subjectID: "fixture-volume-owner", store: store, configPath: "/unused",
                    pressure: SchedulerPressureAuthorityCoordinator(
                        probe: NominalVolumePressure(), repository: store.schedulerAdmissions, clock: Date.init
                    )
                )
                environment.explainClusterPlacement = { manifest, subject in
                    try advisor.explain(manifest: manifest, subjectID: subject, provider: .appleContainerCLI, runtime: "1.0.0", now: Date())
                }
                for arguments in [
                    ["up", "volume-conflict.yaml", "--cluster", "--dry-run", "--json"],
                    ["explain", "placement", "web", "--config", "volume-conflict.yaml", "--json"]
                ] {
                    let refused = HostwrightCLI.run(arguments: arguments, environment: environment)
                    XCTAssertEqual(refused.exitCode, 71, refused.standardError)
                    let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(refused.standardError.utf8)) as? [String: Any])
                    XCTAssertEqual(json["code"] as? String, "HW-SECURITY-001")
                    XCTAssertTrue(refused.standardError.contains("'cache', 'shared'"))
                }
                XCTAssertNil(try ClusterInitialUpJournal(store: store).load(project: conflict))
                XCTAssertTrue(mutations.withLock { $0.isEmpty })

                let next = try await run()
                XCTAssertEqual(next.exitCode, 0, next.standardError)
                let revised = try JSONDecoder().decode(Preview.self, from: Data(next.standardOutput.utf8))
                XCTAssertEqual(Set(revised.placement.replicas.map(\.nodeUUID)), [owner])
                let confirmed = try await run(revised.clusterPlanSHA256)
                XCTAssertEqual(confirmed.exitCode, 0, confirmed.standardError)
                XCTAssertEqual(try topology.owners(projectUUID: project, localProjectID: projectID, volumes: ["cache", "shared"]),
                    ["cache": owner, "shared": owner])
                XCTAssertEqual(try ClusterInitialUpJournal(store: store).load(project: project)?.assignments.keys.map { $0 }, [owner])
                XCTAssertEqual(mutations.withLock { $0 }, [owner])

                let entry = try XCTUnwrap(ClusterInitialUpJournal(store: store).load(project: project))
                try roster.metadata.setCordoned(true, to: owner)
                let drain = DaemonClusterDrainAdmission(store: store, links: links)
                let blocked = try await drain.preview(project: project, node: owner, output: .json)
                XCTAssertEqual(blocked.exitCode, 1)
                let decision = try JSONDecoder().decode(DrainDecision.self, from: Data(blocked.standardOutput.utf8))
                XCTAssertEqual(decision.operationUUID, entry.operationUUID)
                XCTAssertEqual(decision.admitted, [])
                XCTAssertEqual(Set(decision.statefulServices), ["db", "web"])
                XCTAssertEqual(try ClusterInitialUpJournal(store: store).load(project: project), entry)
                XCTAssertEqual(try topology.owners(projectUUID: project, localProjectID: projectID, volumes: ["cache", "shared"]),
                               ["cache": owner, "shared": owner])
                XCTAssertEqual(mutations.withLock { $0 }, [owner])
            }
        }
    }

    private struct Preview: Decodable {
        let clusterPlanSHA256: String
        let placement: ClusterPlacementMap
    }

    private struct DrainDecision: Decodable {
        let operationUUID: UUID
        let admitted: [ClusterReplicaPlacement]
        let statefulServices: [String]
    }

    private struct NominalVolumePressure: HostPressureProbe {
        func sample(at observationTime: Date) -> HostPressureSample { HostPressureSample(observedAt: observationTime) }
    }
}
