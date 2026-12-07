#if HOSTWRIGHT_TEST_RUNTIME
import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightControlPlane
import HostwrightCore
import HostwrightReconciler
import HostwrightScheduler
@testable import HostwrightDaemon
@testable import HostwrightState
import XCTest

final class DaemonClusterRecordedMixedUpTests: XCTestCase {
    func testConfirmedMixedUpKeepsBindMountOnControlAndReplaysExactly() async throws {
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
            .setTaint(try NodeTaint(key: "local-only", effect: .noSchedule)), to: authority.controlNodeUUID)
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
        let workerPlanner = ClusterWorkerLifecyclePlanning(environment: environment(for: worker, store: workerStore, nodeID: fixture.workerID))
        let links = DaemonClusterControlLinks()
        let controller = DaemonClusterLifecycleCommand(store: controlStore, links: links,
            controlEnvironment: { _ in controlEnvironment }, placementPressureProbe: probe)
        let bind = root.appendingPathComponent("control/data", isDirectory: true)
        try FileManager.default.createDirectory(at: bind, withIntermediateDirectories: false)
        let manifest = stateless + "\n" + """
                scheduling:
                  requiredAffinity:
                    - {key: hostwright.io/architecture, operator: in, values: [arm64]}
              bound:
                image: \(reference)
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
                volumes:
                  - {type: bind, source: ./data, target: /data, readOnly: true}
                scheduling:
                  tolerations:
                    - {key: local-only, operator: exists, effect: no-schedule}
            """
        @Sendable func workerOptions(_ request: ClusterWorkerPlanSliceRequest, confirmation: String?) -> LifecycleCLIOptions {
            .init(command: .up, stateDatabasePath: workerStore.path, confirmationPlanSHA256: confirmation,
                dryRun: confirmation == nil, timeoutSeconds: request.timeoutSeconds, parallelism: request.parallelism)
        }
        struct Preview: Decodable {
            let clusterPlanSHA256: String
            let operationUUID: UUID
            let projectUUID: UUID
            let placement: ClusterPlacementMap
        }
        try await fixture.withSession(workerStore: workerStore, planSlice: { request, handoff in
            XCTAssertEqual(handoff.nodeID, ClusterNodeID(uuid: authority.controlNodeUUID))
            do {
                return try workerPlanner.preview(options: workerOptions(request, confirmation: nil), offer: XCTUnwrap(request.offer),
                    operationUUID: request.operationUUID, assignmentGenerations: request.assignmentGenerations,
                    authority: workerAuthority).planSHA256
            } catch {
                XCTFail("Worker preview failed: \(error)")
                throw error
            }
        }, executeSlice: { request, confirmation, _, requireLiveSession in
            do {
                let result = try await workerPlanner.executeOffer(options: workerOptions(request, confirmation: confirmation),
                    offer: XCTUnwrap(request.offer), operationUUID: request.operationUUID, assignmentGenerations: request.assignmentGenerations,
                    authority: workerAuthority, requireLiveSession: requireLiveSession)
                return try DaemonWorkerLifecycleExecution.sliceResult(result, operation: request.operationUUID, store: workerStore)
            } catch {
                XCTFail("Worker execution failed: \(error)")
                throw error
            }
        }, pressureProbe: probe) { session, timeout in
            let report = try await session.readCompatibleCapacity(timeout: timeout)
            try ClusterNodeRepository(store: controlStore).recordWorkerReport(report, authenticatedWorker: .init(
                clusterUUID: authority.clusterUUID, nodeUUID: fixture.workerID, certificateGeneration: authority.authorityGeneration,
                authoritySHA256: session.worker.authorityCertificateSHA256, presentedLeaf: .server(session.worker.certificateSHA256)),
                authority: authority)
            let link = DaemonClusterControlLinks.Link(target: .init(nodeUUID: fixture.workerID, address: "127.0.0.1:4431",
                serverSHA256: session.worker.certificateSHA256), authority: authority, session: session)
            try links.register(link, repository: .init(store: controlStore))
            defer { links.discard(link) }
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
        }
    }
}
#endif
