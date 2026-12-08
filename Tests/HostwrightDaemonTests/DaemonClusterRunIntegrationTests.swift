import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightCommandTransport
import HostwrightControlPlane
import HostwrightCore
import HostwrightHealth
import HostwrightManifest
import HostwrightObservability
import HostwrightPolicy
import HostwrightReconciler
import HostwrightRuntime
import HostwrightScheduler
import Synchronization
import XCTest

@testable import HostwrightDaemon
@testable import HostwrightState

final class DaemonClusterRunIntegrationTests: XCTestCase {
    func testConfirmedFreshRunReplaysWithoutCreatingALifecycleAssignment() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-fresh-run-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let helperRoot = URL(fileURLWithPath: "/tmp/hw-fr-\(UUID().uuidString.prefix(12))", isDirectory: true)
        try FileManager.default.createDirectory(at: helperRoot, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: helperRoot) }
        let control = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        let store = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        try control.migrate()
        try store.migrate()
        let fixture = try MeasuredWorkerLink(controlStore: control)
        let authority = fixture.authority
        let node = fixture.workerID
        try store.withValidatedConnection {
            try $0.run("""
                INSERT INTO cluster_membership (
                    singleton, cluster_uuid, node_uuid, control_node_uuid,
                    ca_certificate_sha256, certificate_generation, membership_epoch
                ) VALUES (1, ?, ?, ?, ?, ?, ?)
                """, bindings: [authority.clusterUUID, node, authority.controlNodeUUID].map { .text($0.uuidString.lowercased()) }
                    + [.text(authority.authoritySHA256), .int64(authority.authorityGeneration), .int64(authority.membershipEpoch)])
        }
        let workerAuthority = try ClusterWorkerAssignmentAuthority(clusterUUID: authority.clusterUUID, nodeUUID: node,
            controlNodeUUID: authority.controlNodeUUID, caSHA256: authority.authoritySHA256, certificateGeneration: authority.authorityGeneration,
            membershipEpoch: authority.membershipEpoch, controlRelease: HostwrightIdentity.version, expiresAt: Date().addingTimeInterval(60))
        let manifest = try ManifestValidator.validated("""
            version: 3
            project: fresh-run
            services:
              api:
                image: local/demo:latest
                command: [/bin/true]
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
            """)
        let canonical = try ManifestCanonicalEncoder.encode(manifest)
        let project = try XCTUnwrap(UUID(uuidString: HostwrightResourceUUID.legacy(kind: "project", identifier: "project-fresh-run")))
        let actor = try bootstrapOperator(control)
        let links = DaemonClusterControlLinks()
        let helper = RunNativeProbe(loseStartReply: false)
        let environment = workerEnvironment(try nativeAdapter(root: helperRoot, helper: helper))
        let dropReceipt = Mutex(true)
        func exchange<Result>(
            controller: SQLiteStateStore, _ body: () async throws -> Result
        ) async throws -> Result {
            try await fixture.withTransport(workerStore: store, executeRun: { request, _, requireLink in
                XCTAssertEqual(request.freshManifest, canonical)
                let receipt = try await DaemonWorkerRunExecution.execute(request, store: store, environment: environment,
                    authority: workerAuthority, requireLink: requireLink)
                if receipt != nil, dropReceipt.withLock({ drop in defer { drop = false }; return drop }) {
                    throw LostReply.worker
                }
                return receipt
            }, previewRun: { request, _, requireLink in
                XCTAssertEqual(request.freshManifest, canonical)
                return try await DaemonWorkerRunExecution.preview(request, store: store, environment: environment,
                    authority: workerAuthority, requireLink: requireLink)
            }, capacityReport: { try Self.fixtureCapacity(store: store, node: node) }) { session, timeout, _, _ in
                let link = DaemonClusterControlLinks.Link(target: .init(nodeUUID: node, address: "127.0.0.1:4431",
                    serverSHA256: session.worker.certificateSHA256), authority: authority, session: session)
                let roster = ClusterNodeRepository(store: controller)
                _ = try await DaemonClusterHeartbeats.registerMeasuredLink(link, repository: .init(store: controller),
                    roster: roster, links: links, events: controller.events, timeout: timeout)
                defer { links.discard(link) }
                return try await body()
            }
        }

        func command(_ controller: SQLiteStateStore) -> DaemonClusterLifecycleCommand {
            .init(store: controller, links: links, authorization: .init(store: controller,
                rbac: .init(repository: controller.rbac), admission: .init(repository: controller.admission)))
        }

        func invoke(_ daemon: DaemonClusterLifecycleCommand, _ arguments: [String], text: String = canonical) async throws -> Output {
            let route = try CLIControlRoute.classify(arguments: arguments).withAuthorizationScope(
                .init(projectIdentifier: project.uuidString.lowercased(), resourceIdentifier: nil))
            guard case .lifecycle(let options) = try CLICommand.parse(arguments: arguments) else {
                throw ClusterAssignmentStateError.invalidBinding
            }
            let request = ControlRequestEnvelope(protocolRevision: .current, requestID: UUID().uuidString.lowercased(),
                operation: route.operation, timeoutMilliseconds: 45_000, body: route.requestBody())
            let result = try await daemon.run(options, text: text, subject: actor.identifier, caller: .init(request: request, actor: actor))
            return try JSONDecoder().decode(Output.self, from: Data(result.standardOutput.utf8))
        }

        let daemon = command(control)
        let (planned, pending) = try await exchange(controller: control) {
            let planned = try await invoke(daemon, ["run", "--cluster", "--service", "api", "--timeout", "10", "--json", "--dry-run"])
            XCTAssertEqual(planned.nodeUUID, node)
            XCTAssertEqual(planned.status, "planned")
            XCTAssertNil(try ClusterControlRunJournal(store: control).load(project: project,
                confirmation: planned.clusterPlanSHA256, authority: authority))
            let alteredManifest = canonical.replacingOccurrences(of: "local/demo:latest", with: "local/other:latest")
            do {
                _ = try await invoke(daemon, planned.retryArguments, text: alteredManifest)
                XCTFail("Controller confirmed a fresh Run after the manifest changed")
            } catch let diagnostic as HostwrightDiagnostic {
                XCTAssertEqual(diagnostic.code, .confirmationMismatch)
            }
            let plannedEffects = await helper.effects
            XCTAssertTrue(plannedEffects.isEmpty)
            return (planned, try await invoke(daemon, planned.retryArguments))
        }
        XCTAssertEqual(pending.status, "unconfirmed")
        XCTAssertFalse(dropReceipt.withLock { $0 })

        let reopened = SQLiteStateStore(configuration: control.configuration)
        let resumed = try await exchange(controller: reopened) {
            try await invoke(command(reopened), planned.retryArguments)
        }
        XCTAssertEqual(resumed.status, "executed")
        XCTAssertEqual(resumed.exitCode, 0)
        XCTAssertEqual(resumed.operationUUID, planned.operationUUID)
        let replay = try await invoke(command(reopened), planned.retryArguments)
        XCTAssertEqual(resumed, replay)
        let effects = await helper.effects
        XCTAssertEqual(effects, [.create, .startToExit, .deleteExact])
        for state in [reopened, store] {
            try state.withValidatedConnection(readOnly: true) {
                XCTAssertEqual(try $0.query("SELECT COUNT(*) FROM projects"), [["0"]])
                XCTAssertEqual(try $0.query("SELECT COUNT(*) FROM cluster_accepted_assignments"), [["0"]])
                XCTAssertEqual(try $0.query("SELECT terminal_status FROM cluster_ephemeral_runs"), [["executed"]])
            }
        }
    }

    func testConfirmedRunSurvivesLostNativeAndWorkerRepliesWithoutRepeatingEffects() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-run-integration-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let helperRoot = URL(fileURLWithPath: "/tmp/hw-run-\(UUID().uuidString.prefix(12))", isDirectory: true)
        try FileManager.default.createDirectory(at: helperRoot, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: helperRoot) }
        let controlStore = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        let workerStore = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        try controlStore.migrate()
        try workerStore.migrate()
        let measured = try MeasuredWorkerLink(controlStore: controlStore)
        let authority = measured.authority
        let worker = measured.workerID
        let actor = try bootstrapOperator(controlStore)
        let helper = RunNativeProbe()
        let runtime = try nativeAdapter(root: helperRoot, helper: helper)
        let environment = workerEnvironment(runtime)
        let manifest = try ManifestValidator.validated("""
            version: 3
            project: run-integration
            services:
              api:
                image: local/demo:latest
                command: [/bin/true]
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
            """)
        let canonical = try ManifestCanonicalEncoder.encode(manifest)
        let project = try XCTUnwrap(UUID(uuidString: HostwrightResourceUUID.legacy(kind: "project", identifier: "project-run-integration")))
        let enrolled = try await installBase(manifest: manifest, project: project, node: worker, authority: authority,
            controlStore: controlStore, executionStore: workerStore, capability: RunNativeProbe.snapshot.canonicalSHA256, fixture: measured)
        let workerAuthority = try XCTUnwrap(enrolled)
        let links = DaemonClusterControlLinks()
        let auditKey = InMemoryAuditSigningKeyStore()
        let workerAudit = TamperEvidentAuditTrail(store: workerStore, keyStore: InMemoryAuditSigningKeyStore())
        let previewCount = Mutex(0)
        let replaceLeafAt = Mutex<String?>(nil)
        let leaf = try XCTUnwrap(ClusterWorkerEndpointRepository(store: controlStore).activeEndpoints(
            generation: authority.authorityGeneration, after: nil, limit: 8, now: Date()
        ).first { $0.nodeUUID == worker }).serverSHA256

        @Sendable func replaceLeaf(_ digest: String, in store: SQLiteStateStore) throws {
            try store.withValidatedConnection {
                try $0.run("UPDATE cluster_nodes SET server_certificate_sha256 = ? WHERE node_uuid = ?",
                           bindings: [.text(digest), .text(worker.uuidString.lowercased())])
            }
        }

        func command(_ store: SQLiteStateStore) -> DaemonClusterLifecycleCommand {
            let audit = ClusterReadAuditHook(trail: TamperEvidentAuditTrail(store: store, keyStore: auditKey)) { event in
                if replaceLeafAt.withLock({ $0 == event.reasonCode }) {
                    try replaceLeaf(String(repeating: "9", count: 64), in: store)
                }
            }
            return .init(store: store, links: links, authorization: .init(store: store,
                rbac: RBACAuthorizationEngine(repository: store.rbac), admission: AdmissionPolicyEngine(repository: store.admission)),
                auditRecorder: audit)
        }
        func invoke(_ daemon: DaemonClusterLifecycleCommand, arguments: [String]) async throws -> Output {
            let route = try CLIControlRoute.classify(arguments: arguments).withAuthorizationScope(
                .init(projectIdentifier: project.uuidString.lowercased(), resourceIdentifier: nil))
            guard case .lifecycle(let options) = try CLICommand.parse(arguments: arguments) else {
                throw ClusterAssignmentStateError.invalidBinding
            }
            let caller = ClusterLifecycleCaller(request: .init(requestID: UUID().uuidString.lowercased(), operation: route.operation,
                timeoutMilliseconds: 45_000, body: route.requestBody()), actor: actor)
            let result = try await daemon.run(options, text: canonical, subject: actor.identifier, caller: caller)
            return try JSONDecoder().decode(Output.self, from: Data(result.standardOutput.utf8))
        }
        func exchange<T>(using state: SQLiteStateStore, loseWorkerReply: Bool = false, body: () async throws -> T) async throws -> T {
            try await measured.withTransport(workerStore: workerStore, executeRun: { request, _, requireLink in
                let receipt = try await DaemonWorkerRunExecution.execute(request, store: workerStore, environment: environment,
                    authority: workerAuthority, requireLink: requireLink)
                if loseWorkerReply, receipt != nil { throw LostReply.worker }
                return receipt
            }, previewRun: { request, _, requireLink in
                previewCount.withLock { $0 += 1 }
                return try await DaemonWorkerRunExecution.preview(request, store: workerStore, environment: environment,
                    authority: workerAuthority, requireLink: requireLink)
            }, workerExecutionAudit: workerAudit) { session, _, _, _ in
                let link = DaemonClusterControlLinks.Link(target: .init(nodeUUID: worker, address: "127.0.0.1:4431",
                    serverSHA256: session.worker.certificateSHA256), authority: authority, session: session)
                try links.register(link, repository: .init(store: state))
                defer { links.discard(link) }
                return try await body()
            }
        }

        let firstControl = command(controlStore)
        let initial = try await exchange(using: controlStore) {
            let arguments = ["run", "--cluster", "--service", "api", "--timeout", "10", "--json", "--dry-run"]
            for (reason, expectedPreviews) in [("cluster.planning.run.issued", 0), ("cluster.planning.run.planned", 1)] {
                replaceLeafAt.withLock { $0 = reason }
                do {
                    _ = try await invoke(firstControl, arguments: arguments)
                    XCTFail("Run returned a preview after its audit replaced the worker's enrolled leaf")
                } catch {
                    XCTAssertEqual(error as? ClusterWorkerRemovalError, .workerDenied)
                }
                XCTAssertEqual(previewCount.withLock { $0 }, expectedPreviews)
                XCTAssertTrue(links.snapshot().contains { $0.target.nodeUUID == worker })
                replaceLeafAt.withLock { $0 = nil }
                try replaceLeaf(leaf, in: controlStore)
            }
            let preview = try await invoke(firstControl, arguments: arguments)
            XCTAssertEqual(preview.status, "planned")
            XCTAssertNil(try ClusterControlRunJournal(store: controlStore).load(project: project,
                confirmation: preview.clusterPlanSHA256, authority: authority))
            XCTAssertTrue(try runEvents(controlStore, operation: preview.operationUUID).isEmpty)
            let pending = try await invoke(firstControl, arguments: preview.retryArguments)
            XCTAssertEqual(pending.status, "unconfirmed")
            return pending
        }
        let reopened = SQLiteStateStore(configuration: controlStore.configuration)
        let second = try await exchange(using: reopened, loseWorkerReply: true) {
            try await invoke(command(reopened), arguments: initial.retryArguments)
        }
        XCTAssertEqual(second.status, "unconfirmed")
        XCTAssertEqual(second.operationUUID, initial.operationUUID)
        XCTAssertEqual(try runEvents(reopened, operation: initial.operationUUID).keys.sorted(), [ClusterEventKind.placementDecided.rawValue])
        let workerEvents = try runEvents(workerStore, operation: initial.operationUUID)
        XCTAssertEqual(workerEvents.keys.sorted(),
                       [ClusterEventKind.assignmentAccepted.rawValue, ClusterEventKind.assignmentCompleted.rawValue])
        XCTAssertTrue(workerEvents.values.allSatisfy { $0.nodeUUID == worker })
        try reopened.withValidatedConnection { connection in
            try connection.run("""
                CREATE TRIGGER reject_run_completion_event BEFORE INSERT ON event_ledger
                WHEN NEW.type = 'cluster.assignment.completed'
                BEGIN SELECT RAISE(ABORT, 'completion event refused'); END
                """)
        }
        do {
            _ = try await exchange(using: reopened) { try await invoke(command(reopened), arguments: second.retryArguments) }
            XCTFail("A failed event write must roll back the completion.")
        } catch {
            XCTAssertTrue(String(describing: error).contains("completion event refused"))
        }
        XCTAssertTrue(try ClusterControlRunJournal(store: reopened).hasPendingRun(project: project))
        XCTAssertFalse(try ClusterControlRunJournal(store: reopened).allocation(node: worker).runs.isEmpty)
        try reopened.withValidatedConnection { try $0.run("DROP TRIGGER reject_run_completion_event") }
        let final = try await exchange(using: reopened) {
            try await invoke(command(reopened), arguments: second.retryArguments)
        }
        XCTAssertEqual(final.status, "executed")
        XCTAssertEqual(final.exitCode, 0)
        XCTAssertEqual(final.operationUUID, initial.operationUUID)
        XCTAssertEqual(final.nodeUUID, worker)
        let offlineReplay = try await invoke(command(reopened), arguments: final.retryArguments)
        XCTAssertEqual(offlineReplay, final)
        let effects = await helper.effects
        XCTAssertEqual(effects, [.create, .startToExit, .deleteExact])
        XCTAssertTrue(try ClusterControlRunJournal(store: reopened).allocation(node: worker).runs.isEmpty)
        let controlEvents = try runEvents(reopened, operation: final.operationUUID)
        XCTAssertEqual(controlEvents.keys.sorted(), [ClusterEventKind.assignmentCompleted.rawValue, ClusterEventKind.placementDecided.rawValue])
        XCTAssertTrue(controlEvents.values.allSatisfy { $0.nodeUUID == worker })
        XCTAssertNotNil(controlEvents[ClusterEventKind.assignmentCompleted.rawValue]?.assignmentLatencyMilliseconds)
        let replayedWorkerEvents = try runEvents(workerStore, operation: final.operationUUID)
        XCTAssertEqual(replayedWorkerEvents.keys.sorted(), workerEvents.keys.sorted())
        XCTAssertTrue(replayedWorkerEvents.values.allSatisfy { $0.nodeUUID == worker })

        func previewRecords(_ trail: TamperEvidentAuditTrail) throws -> [AuditRecord] {
            let export = try trail.exportVerified()
            XCTAssertEqual(try TamperEvidentAuditTrail.verifyExport(export).health, .healthy)
            return try JSONDecoder().decode(AuditExportBundle.self, from: export).records.map(\.record)
                .filter { $0.reasonCode.hasPrefix("cluster.planning.run.")
                    && $0.operationRef == final.operationUUID.uuidString.lowercased() }
        }
        let controlPreview = try previewRecords(TamperEvidentAuditTrail(store: reopened, keyStore: auditKey))
        let workerPreview = try previewRecords(workerAudit)
        XCTAssertEqual(controlPreview.map(\.outcome), ["issued", "planned"])
        XCTAssertEqual(workerPreview.map(\.outcome), ["accepted", "planned"])
        XCTAssertEqual(Set(controlPreview.compactMap(\.requestID)).count, 1)
        XCTAssertEqual(controlPreview.map(\.requestID), workerPreview.map(\.requestID))
        XCTAssertEqual(controlPreview.map(\.payloadDigest), workerPreview.map(\.payloadDigest))
        XCTAssertEqual(Set(controlPreview.compactMap(\.operationRef)), [final.operationUUID.uuidString.lowercased()])
        XCTAssertEqual(controlPreview.map(\.operationRef), workerPreview.map(\.operationRef))
        XCTAssertEqual(controlPreview.map(\.target), workerPreview.map(\.target))
    }

    func testControlRunRecoversLostStartAndDeleteRepliesAndRejectsDifferentManifestPath() async throws {
        try await checkControlRun(fresh: false)
    }

    func testFreshControlRunRecoversWithoutCreatingAProject() async throws {
        try await checkControlRun(fresh: true)
    }

    private func checkControlRun(fresh: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-run-control-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let helperRoot = URL(fileURLWithPath: "/tmp/hw-run-\(UUID().uuidString.prefix(12))", isDirectory: true)
        try FileManager.default.createDirectory(at: helperRoot, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: helperRoot) }
        let store = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        try store.migrate()
        _ = try MeasuredWorkerLink.makeWorkers(controlStore: store, count: 0)
        let authority = try XCTUnwrap(ClusterWorkerRemovalRepository(store: store).controlAuthority())
        let actor = try bootstrapOperator(store)
        let helper = RunNativeProbe(loseDeleteReply: true)
        let environment = workerEnvironment(try nativeAdapter(root: helperRoot, helper: helper))
        let manifest = try ManifestValidator.validated("""
            version: 3
            project: run-control
            services:
              api:
                image: local/demo:latest
                command: [/bin/true]
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
            """)
        let canonical = try ManifestCanonicalEncoder.encode(manifest)
        let project = try XCTUnwrap(UUID(uuidString: HostwrightResourceUUID.legacy(kind: "project", identifier: "project-run-control")))
        let path = root.appendingPathComponent("hostwright.yml").path
        if fresh {
            let now = Date()
            let roster = ClusterNodeRepository(store: store)
            let identity = try XCTUnwrap(roster.localControlIdentity())
            let report = try Self.fixtureCapacity(store: store, node: authority.controlNodeUUID, now: now)
            try roster.recordLocalControlReport(report, identity: identity, now: now)
        } else {
            _ = try await installBase(manifest: manifest, project: project, node: authority.controlNodeUUID, authority: authority,
                controlStore: store, executionStore: store, capability: RunNativeProbe.snapshot.canonicalSHA256,
                controlPath: path)
        }
        func command(_ state: SQLiteStateStore) -> DaemonClusterLifecycleCommand {
            .init(store: state, links: DaemonClusterControlLinks(), authorization: .init(store: state,
                rbac: RBACAuthorizationEngine(repository: state.rbac), admission: AdmissionPolicyEngine(repository: state.admission)),
                controlEnvironment: { _ in environment })
        }
        func invoke(_ daemon: DaemonClusterLifecycleCommand, path: String, confirmation: String?) async throws -> Output {
            let arguments = ["run", path, "--cluster", "--service", "api", "--timeout", "10", "--json"] +
                (confirmation.map { ["--confirm-plan", $0] } ?? ["--dry-run"])
            let route = try CLIControlRoute.classify(arguments: arguments).withAuthorizationScope(
                .init(projectIdentifier: project.uuidString.lowercased(), resourceIdentifier: nil))
            guard case .lifecycle(let options) = try CLICommand.parse(arguments: arguments) else {
                throw ClusterAssignmentStateError.invalidBinding
            }
            let caller = ClusterLifecycleCaller(request: .init(requestID: UUID().uuidString.lowercased(), operation: route.operation,
                timeoutMilliseconds: 45_000, body: route.requestBody()), actor: actor)
            let result = try await daemon.run(options, text: canonical, subject: actor.identifier, caller: caller)
            return try JSONDecoder().decode(Output.self, from: Data(result.standardOutput.utf8))
        }

        let daemon = command(store)
        let preview = try await invoke(daemon, path: path, confirmation: nil)
        XCTAssertEqual(preview.status, "planned")
        XCTAssertEqual(preview.nodeUUID, authority.controlNodeUUID)
        do {
            _ = try await invoke(daemon, path: path + ".other", confirmation: preview.clusterPlanSHA256)
            XCTFail("A confirmation must retain the exact control manifest path.")
        } catch let diagnostic as HostwrightDiagnostic {
            XCTAssertEqual(diagnostic.code, .confirmationMismatch)
        }
        let pending = try await invoke(daemon, path: path, confirmation: preview.clusterPlanSHA256)
        XCTAssertEqual(pending.status, "unconfirmed")
        let reopened = SQLiteStateStore(configuration: store.configuration)
        let journal = ClusterControlRunJournal(store: reopened)
        XCTAssertFalse(try journal.allocation(node: authority.controlNodeUUID).runs.isEmpty)
        let pendingDelete = try await invoke(command(reopened), path: path, confirmation: preview.clusterPlanSHA256)
        XCTAssertEqual(pendingDelete.status, "unconfirmed")
        XCTAssertFalse(try journal.allocation(node: authority.controlNodeUUID).runs.isEmpty)
        let finished = try await invoke(command(reopened), path: path, confirmation: preview.clusterPlanSHA256)
        XCTAssertEqual(finished.operationUUID, preview.operationUUID)
        XCTAssertEqual(finished.status, "executed")
        XCTAssertEqual(finished.exitCode, 0)
        let replay = try await invoke(command(reopened), path: path, confirmation: preview.clusterPlanSHA256)
        XCTAssertEqual(replay, finished)
        let effects = await helper.effects
        XCTAssertEqual(effects, [.create, .startToExit, .deleteExact])
        XCTAssertTrue(try journal.allocation(node: authority.controlNodeUUID).runs.isEmpty)
        let events = try runEvents(reopened, operation: finished.operationUUID)
        XCTAssertEqual(events.keys.sorted(), [
            ClusterEventKind.assignmentAccepted.rawValue, ClusterEventKind.assignmentCompleted.rawValue, ClusterEventKind.placementDecided.rawValue
        ])
        XCTAssertTrue(events.values.allSatisfy { $0.nodeUUID == authority.controlNodeUUID })
        XCTAssertNotNil(events[ClusterEventKind.assignmentCompleted.rawValue]?.assignmentLatencyMilliseconds)
        if fresh {
            try reopened.withValidatedConnection(readOnly: true) {
                XCTAssertEqual(try $0.query("SELECT COUNT(*) FROM projects"), [["0"]])
                XCTAssertEqual(try $0.query("SELECT COUNT(*) FROM cluster_operation_groups"), [["0"]])
                XCTAssertEqual(try $0.query("SELECT terminal_status FROM cluster_ephemeral_runs"), [["executed"]])
            }
        }
    }

    private struct Output: Decodable, Equatable {
        let clusterPlanSHA256: String
        let operationUUID: UUID
        let status: String
        let nodeUUID: UUID
        let exitCode: Int32?
        let retryArguments: [String]
    }

    private enum LostReply: Error { case worker }

    private func runEvents(_ store: SQLiteStateStore, operation: UUID) throws -> [String: ClusterEventPayload] {
        var events: [String: ClusterEventPayload] = [:]
        for event in try store.events.loadAll() {
            guard let payload = ClusterEventPayload.decode(event), payload.clusterOperationUUID == operation else { continue }
            XCTAssertNil(events.updateValue(payload, forKey: event.type), "Run replay added duplicate \(event.type) events.")
        }
        return events
    }

    private func workerEnvironment(_ runtime: AppleContainerizationRuntimeAdapter) -> CLIEnvironment {
        var environment = CLIEnvironment.live
        environment.runtimeAdapterForProvider = { _ in runtime }
        return environment
    }

    private func bootstrapOperator(_ store: SQLiteStateStore) throws -> LocalSubject {
        let subject = "run-integration-operator"
        let code = CodeIdentity(teamIdentifier: "TESTTEAM01", signingIdentifier: "hostwright-run-fixture",
            codeDirectoryHash: String(repeating: "a", count: 40), validationMode: .installedRequirement)
        let stamp = ISO8601DateFormatter().string(from: Date())
        try store.controlIdentities.bootstrap(.init(subjectID: subject, userID: 501, codeIdentity: code,
            declaredBySubjectID: subject, declaredAt: stamp, updatedAt: stamp))
        try store.rbac.bootstrapDefaultRolesAndOwner(subjectID: subject, timestamp: stamp)
        return .init(identifier: subject, userID: 501, codeIdentityHash: code.codeDirectoryHash)
    }

    private func installBase(
        manifest: HostwrightManifest, project: UUID, node: UUID, authority: ClusterWorkerRemovalAuthority,
        controlStore: SQLiteStateStore, executionStore: SQLiteStateStore, capability: String,
        fixture: MeasuredWorkerLink? = nil, controlPath: String? = nil
    ) async throws -> ClusterWorkerAssignmentAuthority? {
        let name = try XCTUnwrap(manifest.project)
        let projectID = "project-\(name)"
        let placement = ClusterPlacementMap(projectUUID: project, replicas: [
            .init(serviceName: "api", replicaIndex: 0, nodeUUID: node, epoch: 1),
        ])
        let inputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: ManifestCanonicalEncoder.encode(manifest),
            canonicalPlacementMapJSON: String(decoding: ControlPlaneCanonicalJSON.encode(placement), as: UTF8.self))
        let operation = UUID()
        let fence = UUID()
        let prior = try LifecyclePlan(command: .up, projectID: projectID, projectName: name, projectResourceUUID: project.uuidString.lowercased(),
            projectGeneration: 1, providerID: .appleContainerization, providerGeneration: 1, manifestSHA256: inputs.manifestSHA256,
            observationSHA256: inputs.placementMapSHA256, capabilitySHA256: capability, nodes: [],
            clusterScope: .init(nodeUUID: node, assignmentGeneration: 1, placementMapSHA256: inputs.placementMapSHA256,
                fencingToken: fence, operationUUID: operation, remoteGates: []))
        let binding = try ClusterAssignmentBinding(assignmentUUID: UUID(), projectUUID: project, generation: 1, fencingToken: fence,
            manifestSHA256: inputs.manifestSHA256, placementMapSHA256: inputs.placementMapSHA256, nodePlanSHA256: prior.planSHA256)
        var workerAuthority: ClusterWorkerAssignmentAuthority?
        if fixture != nil {
            let enrolled = try ClusterWorkerAssignmentAuthority(clusterUUID: authority.clusterUUID, nodeUUID: node,
                controlNodeUUID: authority.controlNodeUUID, caSHA256: authority.authoritySHA256, certificateGeneration: authority.authorityGeneration,
                membershipEpoch: authority.membershipEpoch, controlRelease: HostwrightIdentity.version, expiresAt: Date().addingTimeInterval(90))
            try executionStore.withValidatedConnection { connection in
                try connection.run("""
                    INSERT INTO cluster_membership (singleton, cluster_uuid, node_uuid, control_node_uuid, ca_certificate_sha256,
                        certificate_generation, membership_epoch) VALUES (1, ?, ?, ?, ?, ?, ?)
                    """, bindings: [authority.clusterUUID, node, authority.controlNodeUUID].map { .text($0.uuidString.lowercased()) }
                        + [.text(authority.authoritySHA256), .int64(authority.authorityGeneration), .int64(authority.membershipEpoch)])
            }
            _ = try ClusterWorkerAssignmentJournal(store: executionStore).accept(binding, inputs: inputs, operationUUID: operation, authority: enrolled)
            workerAuthority = enrolled
        }
        let timestamp = ISO8601DateFormatter().string(from: Date())
        try executionStore.desiredStates.registerProjectForAdmission(.init(id: projectID, name: name, manifestPath: nil, manifestHash: inputs.manifestSHA256,
            createdAt: timestamp, updatedAt: timestamp, resourceUUID: project.uuidString.lowercased(), manifestVersion: 3,
            mutationProvider: RuntimeProviderID.appleContainerization.rawValue, providerGeneration: 1))
        let group = try OperationGroupRecord(id: UUID().uuidString.lowercased(), operationID: operation.uuidString.lowercased(),
            groupKind: "lifecycle-v1", projectID: projectID, serviceName: nil, plannedActionType: "up", status: .succeeded,
            groupIdempotencyKey: prior.planSHA256, planHash: prior.planSHA256, checkpoint: "verified", lockOwner: nil, lockExpiresAt: nil,
            rollbackAvailable: false, manualRecoveryHintRedacted: "", createdAt: timestamp, updatedAt: timestamp,
            metadataJSONRedacted: "{}", fencingToken: fence.uuidString.lowercased(), intentJSONRedacted: LifecyclePersistedIntentCodec.encode(prior))
        try executionStore.withValidatedConnection { try executionStore.operationGroups.insert(group, on: $0) }

        let roster = ClusterNodeRepository(store: controlStore)
        let report: ClusterNodeCapacityReport
        if let fixture {
            report = try await fixture.ingestMeasurement(from: executionStore, into: roster,
                capacityReport: { try Self.fixtureCapacity(store: executionStore, node: node) })
        } else {
            let now = Date()
            let identity = try XCTUnwrap(roster.localControlIdentity())
            report = try Self.fixtureCapacity(store: controlStore, node: node, now: now)
            try roster.recordLocalControlReport(report, identity: identity, now: now)
        }
        let status = try XCTUnwrap(roster.load(nameOrUUID: node.uuidString))
        let pin = ClusterNodeRepository.PlacementPin(name: status.name, metadataDigest: try XCTUnwrap(status.placementMetadataDigest()), report: report)
        let reference = try ClusterNodePlanReference(nodeUUID: node, assignmentGeneration: 1, nodePlanSHA256: prior.planSHA256)
        let digest = try ClusterPlanCommitment(nodePlans: [reference]).clusterPlanSHA256
        let initial = ClusterInitialUpJournal(store: controlStore)
        _ = try initial.begin(operation: operation, project: project, planSHA256: digest, inputs: inputs,
            options: .init(authority: authority, subject: "run-integration-operator", timeoutSeconds: 10, parallelism: 1, controlManifestPath: controlPath),
            assignments: [node: binding], placementPins: [node: pin], authority: authority)
        try initial.record(operation: operation, project: project, node: node, outcome: .init(status: .executed), authority: authority)
        return workerAuthority
    }

    private static func fixtureCapacity(store: SQLiteStateStore, node: UUID, now: Date = Date()) throws -> ClusterNodeCapacityReport {
        let repository = store.schedulerAdmissions
        let capacity = try ResourceVector(["cpu": 4, "memory": 8 * 1_024 * 1_024 * 1_024])
        let persisted = try repository.nodeCapacity(nodeID: node)
        let snapshot = try persisted ?? repository.recordNodeCapacity(snapshot: .init(nodeID: node, capacity: capacity,
            generation: 1, observedAt: ISO8601DateFormatter().string(from: now)))
        let coordinator = SchedulerPressureAuthorityCoordinator(probe: RunFixturePressure(), repository: repository, clock: { now })
        _ = try coordinator.refresh(nodeIDs: [node])
        let pressure = try XCTUnwrap(repository.hostPressure(nodeID: node))
        return try .init(capacity: snapshot, pressure: pressure)
    }

    private func nativeAdapter(root: URL, helper: RunNativeProbe) throws -> AppleContainerizationRuntimeAdapter {
        let executable = root.appendingPathComponent("hostwright-containerization-helper")
        let configuration = root.appendingPathComponent("containerization-helper.json")
        XCTAssertTrue(FileManager.default.createFile(atPath: executable.path, contents: Data("fixture".utf8), attributes: [.posixPermissions: 0o700]))
        XCTAssertTrue(FileManager.default.createFile(atPath: configuration.path, contents: Data("{}".utf8), attributes: [.posixPermissions: 0o600]))
        let client = ContainerizationHelperClient(configuration: try .init(executableURL: executable, configurationURL: configuration,
            runtimeDirectoryURL: root.appendingPathComponent("runtime")), launcher: .init { _ in
                XCTFail("The Run integration must use its framed test transport.")
                throw ClusterAssignmentStateError.invalidAuthority
            }, transport: .init { frame, _, _, _ in try await helper.exchange(frame) })
        return AppleContainerizationRuntimeAdapter(client: client)
    }
}

private struct RunFixturePressure: HostPressureProbe {
    func sample(at observationTime: Date) -> HostPressureSample { HostPressureSample(observedAt: observationTime) }
}

private actor RunNativeProbe {
    private struct Route: Decodable { let operation: ContainerizationHelperOperation }
    private let loseStartReply: Bool
    private let loseDeleteReply: Bool
    private var container: RuntimeInventoryContainer?

    init(loseStartReply: Bool = true, loseDeleteReply: Bool = false) {
        self.loseStartReply = loseStartReply
        self.loseDeleteReply = loseDeleteReply
    }

    private(set) var effects: [ContainerizationHelperOperation] = []

    static let snapshot = RuntimeCapabilitySnapshot(descriptor: .init(providerID: .appleContainerization, components: [
        .init(identifier: .appleContainerizationHelper, version: "1.1.0", build: "test", fingerprint: String(repeating: "a", count: 64)),
        .init(identifier: .containerizationHelperProtocolV1, version: "1", build: "test", fingerprint: String(repeating: "b", count: 64)),
        .init(identifier: .appleContainerizationFramework, version: "0.35.0", build: "test", fingerprint: String(repeating: "c", count: 64)),
    ], minimumMacOSVersion: RuntimeProviderCapabilityContract.minimumMacOSVersion, supportedArchitectures: [.arm64]),
        host: .init(macOSVersion: .init(major: 26), macOSBuild: "25A1", architecture: .arm64),
        features: RuntimeProviderFeature.knownValues.map { .init(feature: $0, state: .available, reason: .implemented) })

    func exchange(_ frame: Data) throws -> ContainerizationHelperTransportResponse {
        let payload = try ContainerizationHelperFraming.decodeSingleFrame(frame)
        let operation = try JSONDecoder().decode(Route.self, from: payload).operation
        switch operation {
        case .negotiate:
            let request = try ContainerizationHelperCanonicalJSON.decodeRequest(ContainerizationHelperEmptyPayload.self, from: payload)
            return try reply(request, result: Self.snapshot)
        case .observePassive:
            let request = try ContainerizationHelperCanonicalJSON.decodeRequest(ContainerizationHelperEmptyPayload.self, from: payload)
            let machine = RuntimeInventoryMachine(state: .running, operatingSystem: "macOS 26", architecture: "arm64", runtimeVersion: "1.1.0", services: [])
            let inventory = try RuntimeInventoryBuilder.build(machine: machine, containers: [container].compactMap { $0 }, images: [], networks: [], volumes: [])
            return try reply(request, result: ContainerizationHelperObservation(inventory: inventory))
        case .localImageEvidence:
            let request = try ContainerizationHelperCanonicalJSON.decodeRequest(ContainerizationHelperImageRequest.self, from: payload)
            let digest = "sha256:" + String(repeating: "d", count: 64)
            XCTAssertTrue(["local/demo:latest", "local/demo@\(digest)"].contains(request.payload.reference))
            return try reply(request, result: ContainerizationHelperImageEvidence(RuntimeLocalImageEvidence(reference: request.payload.reference,
                descriptorDigest: digest, variantDigest: digest, architecture: "arm64", operatingSystem: "linux")))
        case .create:
            let request = try ContainerizationHelperCanonicalJSON.decodeRequest(ContainerizationHelperCreatePayload.self, from: payload)
            XCTAssertNil(container)
            XCTAssertEqual(request.payload.command, ["/bin/true"])
            XCTAssertGreaterThan(try XCTUnwrap(request.payload.runDispatchDeadlineMilliseconds),
                Int64(Date().timeIntervalSince1970 * 1_000))
            let labels = Dictionary(uniqueKeysWithValues: request.payload.labels.map { ($0.key, $0.value) })
            let owner = try XCTUnwrap(RuntimeManagedResourceIdentity.ownershipEvidence(from: labels, expectedProviderID: .appleContainerization))
            container = .init(runtimeID: UUID().uuidString.lowercased(), name: request.payload.resourceIdentifier,
                imageID: request.payload.image.variantDigest, imageReference: request.payload.image.reference, lifecycle: .stopped,
                health: .init(availability: .unsupported), labels: request.payload.labels, ownership: owner,
                initConfiguration: .init(executable: "/bin/true", arguments: [], environment: []), ports: [], mounts: [], networks: [], services: [])
            effects.append(operation)
            return try reply(request, result: ContainerizationHelperMutationResult(resourceIdentifier: request.payload.resourceIdentifier,
                lifecycle: .stopped, verified: true))
        case .startToExit:
            let request = try ContainerizationHelperCanonicalJSON.decodeRequest(ContainerizationHelperRunPayload.self, from: payload)
            let context = try XCTUnwrap(request.mutationContext)
            try request.payload.requireMatching(context)
            let current = try requiredContainer(request.payload.instance)
            XCTAssertEqual(current.lifecycle, .stopped)
            XCTAssertEqual(request.payload.timeoutSeconds, 10)
            let exit = RuntimeInventoryInitExit(operationID: context.operationID, exitCode: 0)
            container = .init(runtimeID: current.runtimeID, name: current.name, imageID: current.imageID, imageReference: current.imageReference,
                lifecycle: .exited, health: current.health, labels: current.labels, ownership: current.ownership, initExit: exit,
                initConfiguration: current.initConfiguration, ports: [], mounts: [], networks: [], services: [])
            effects.append(operation)
            return try reply(request, result: RuntimeExitedInstance(runtimeInstanceID: current.runtimeID, initExit: exit), loseReply: loseStartReply)
        case .deleteExact:
            let request = try ContainerizationHelperCanonicalJSON.decodeRequest(ContainerizationHelperInstancePayload.self, from: payload)
            try request.payload.requireMatching(XCTUnwrap(request.mutationContext))
            let current = try requiredContainer(request.payload)
            XCTAssertEqual(current.lifecycle, .exited)
            container = nil
            effects.append(operation)
            return try reply(request, result: ContainerizationHelperMutationResult(resourceIdentifier: current.name, lifecycle: .missing, verified: true),
                loseReply: loseDeleteReply)
        default:
            XCTFail("Unexpected native operation \(operation.rawValue).")
            throw ClusterAssignmentStateError.invalidBinding
        }
    }

    private func requiredContainer(_ proof: ContainerizationHelperInstancePayload) throws -> RuntimeInventoryContainer {
        let current = try XCTUnwrap(container)
        guard UUID(uuidString: current.runtimeID) == proof.runtimeInstanceUUID, current.ownership == proof.expectedOwnership,
              current.name == proof.resourceIdentifier else { throw ClusterAssignmentStateError.invalidBinding }
        return current
    }

    private func reply<P: Codable & Sendable, R: Codable & Sendable>(
        _ request: ContainerizationHelperRequest<P>, result: R, loseReply: Bool = false
    ) throws -> ContainerizationHelperTransportResponse {
        let reply = ContainerizationHelperResultEnvelope(requestID: loseReply ? UUID() : request.requestID,
            operation: request.operation, result: result)
        return .init(frame: try ContainerizationHelperFraming.frame(ContainerizationHelperCanonicalJSON.encode(reply)), peerProcessID: 7)
    }
}
