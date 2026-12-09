import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightCommandTransport
import HostwrightControlPlane
import HostwrightCore
import HostwrightHealth
import HostwrightManifest
import HostwrightPolicy
import HostwrightReconciler
import HostwrightScheduler
import Synchronization
import XCTest
@testable import HostwrightDaemon
@testable import HostwrightState

final class DaemonClusterAutomaticReplacementTests: XCTestCase {
#if HOSTWRIGHT_TEST_RUNTIME
    func testControlStartsStatelessReplacementWithOnlyOneWorkerAndRetainsQueue() async throws {
        try await exerciseTwoNodeMove(planned: false)
    }

    func testPlannedDrainToControlWaitsForSourceStopAndReplaysAfterReopen() async throws {
        try await exerciseTwoNodeMove(planned: true)
    }

    private func exerciseTwoNodeMove(planned: Bool) async throws {
        let home = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("hw-two-node-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: home) }
        let manifestFile = home.appendingPathComponent("hostwright.yaml")
        let digest = String(repeating: "a", count: 64)
        let workerWithQueue = """
            version: 3
            project: partition-rehearsal
            imagePolicy: require-digest
            volumes:
              queue-data: {capacity: 1MiB}
            services:
              web:
                image: registry.invalid/web@sha256:\(digest)
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
              queue:
                image: registry.invalid/queue@sha256:\(digest)
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
                volumes: ["queue-data:/var/lib/queue"]
            """
        let runtimeManifest = home.appendingPathComponent("runtime.yaml")
        let portable = """
            version: 3
            project: partition-rehearsal
            imagePolicy: require-digest
            services:
              web:
                image: registry.invalid/web@sha256:\(digest)
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
                scheduling: {disruption: {maxUnavailable: 1}}
            """
        let manifestText = planned ? portable : workerWithQueue
        try portable.write(to: runtimeManifest, atomically: true, encoding: .utf8)
        try manifestText.write(to: manifestFile, atomically: true, encoding: .utf8)
        let node = try HostwrightTestRuntimeCommand.node(arguments: ["--node-home", home.path, "--foreground", "--config", runtimeManifest.path])
        let controlStore = SQLiteStateStore(configuration: node.configuration.stateStoreConfiguration)
        let workerStore = SQLiteStateStore(path: home.appendingPathComponent("worker.sqlite").path)
        try controlStore.migrate()
        try workerStore.migrate()
        let worker = try MeasuredWorkerLink(controlStore: controlStore)
        let authority = worker.authority
        let control = authority.controlNodeUUID
        let roster = ClusterNodeRepository(store: controlStore)
        let sourceReport = try await worker.ingestMeasurement(from: workerStore, into: roster, pressureProbe: ReplacementTestPressure())
        let sourceNode = try XCTUnwrap(roster.load(nameOrUUID: worker.workerID.uuidString))
        let sourcePin = ClusterNodeRepository.PlacementPin(name: sourceNode.name,
            metadataDigest: try XCTUnwrap(sourceNode.placementMetadataDigest()), report: sourceReport)
        let subject = "replacement-fixture"
        let stamp = ISO8601DateFormatter().string(from: Date())
        try controlStore.controlIdentities.bootstrap(.init(subjectID: subject, userID: 501,
            codeIdentity: .init(teamIdentifier: "TESTTEAM01", signingIdentifier: "hostwright-replacement-fixture",
                codeDirectoryHash: String(repeating: "a", count: 40), validationMode: .installedRequirement),
            declaredBySubjectID: subject, declaredAt: stamp, updatedAt: stamp))
        try controlStore.rbac.bootstrapDefaultRolesAndOwner(subjectID: subject, timestamp: stamp)
        let generation = try XCTUnwrap(controlStore.controlIdentities.loadIdentity(subject)).generation
        let policy = ClusterAutoReplacementPolicy(store: controlStore)
        try policy.setEnabled(true, authority: authority, subject: subject, generation: generation)

        let project = try XCTUnwrap(UUID(uuidString: HostwrightResourceUUID.legacy(kind: "project", identifier: "project-partition-rehearsal")))
        let originalOperation = UUID()
        let originalQueue = ClusterReplicaPlacement(serviceName: "queue", replicaIndex: 0, nodeUUID: worker.workerID, epoch: 1)
        let originalWeb = ClusterReplicaPlacement(serviceName: "web", replicaIndex: 0, nodeUUID: worker.workerID, epoch: 1)
        let original = ClusterPlacementMap(projectUUID: project, replicas: planned ? [originalWeb] : [originalQueue, originalWeb])
        let inputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: ManifestCanonicalEncoder.encode(ManifestValidator.validated(manifestText)),
            canonicalPlacementMapJSON: String(decoding: ControlPlaneCanonicalJSON.encode(original), as: UTF8.self))
        let binding = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: project, generation: 1,
            fencingToken: UUID(), inputs: inputs).confirmed(nodePlanSHA256: digest)
        let journal = ClusterInitialUpJournal(store: controlStore)
        _ = try journal.begin(operation: originalOperation, project: project, planSHA256: digest, inputs: inputs,
            options: .init(authority: authority, subject: subject, timeoutSeconds: 20, parallelism: 1, sourceManifestPath: manifestFile.path),
            assignments: [worker.workerID: binding], placementPins: [worker.workerID: sourcePin], authority: authority)
        try journal.record(operation: originalOperation, project: project, node: worker.workerID,
            outcome: .init(status: .executed), authority: authority)
        let oldHeartbeat = Int64(Date().timeIntervalSince1970 * 1_000) - 125_000
        if !planned {
            try controlStore.withValidatedConnection {
                try $0.run("UPDATE cluster_nodes SET last_heartbeat_at_ms = ? WHERE node_uuid = ?",
                    bindings: [.int64(oldHeartbeat), .text(worker.workerID.uuidString.lowercased())])
            }
        }

        let sampler = ClusterControlCapacitySampler(store: controlStore)
        let pressure = SchedulerPressureAuthorityCoordinator(probe: ReplacementTestPressure(), repository: controlStore.schedulerAdmissions, clock: { Date() })
        let sampled = try sampler.measure(nodeID: control, pressure: pressure)
        try roster.recordLocalControlReport(sampled, identity: XCTUnwrap(roster.localControlIdentity()), now: Date())
        var configured = node.environment
        configured.clusterWorkerResetRuntimeMode = .isolatedRecording
        configured.readTextFile = { path in
            XCTAssertEqual(path, manifestFile.path)
            return try String(contentsOfFile: path, encoding: .utf8)
        }
        configured.lifecycleScheduler = LifecycleSchedulerContext(subjectID: subject) {
            let now = Date()
            let report = try sampler.measure(nodeID: control, now: now, pressure: pressure)
            return .init(capacity: report.capacity, pressure: report.pressure, configDigest: digest,
                profileDigest: digest, labels: ["hostwright.io/architecture": "arm64"], observedAt: now)
        }
        let environment = configured
        let links = DaemonClusterControlLinks()
        let admission = DaemonClusterDrainAdmission(store: controlStore, links: links, controlEnvironment: { _ in environment })
        if planned {
            try roster.metadata.setCordoned(true, to: worker.workerID)
            let stopDigest = String(repeating: "e", count: 64)
            let attempts = Mutex<[UUID]>([])
            try await worker.withSession(workerStore: workerStore, planSlice: { request, _ in
                XCTAssertEqual(request.command, .stop)
                XCTAssertEqual(request.supersededStop?.predecessor, binding)
                let offer = try XCTUnwrap(request.offer)
                XCTAssertEqual(offer.generation, binding.generation + 1)
                let proposed = try ClusterSupersededStopPlan.placementMap(offer.inputs, project: project)
                XCTAssertEqual(proposed.replicas, [.init(serviceName: "web", replicaIndex: 0, nodeUUID: control, epoch: 2)])
                return stopDigest
            }, executeSlice: { request, confirmation, _, authorize in
                try authorize()
                XCTAssertEqual(confirmation, stopDigest)
                let first = attempts.withLock { operations in
                    operations.append(request.operationUUID)
                    return operations.count == 1
                }
                if first { throw ClusterEnrolledLinkError.invalidHandshake }
                return .init(status: .alreadySucceeded, operationUUID: request.operationUUID, nodePlanSHA256: confirmation)
            }, pressureProbe: ReplacementTestPressure()) { session, _ in
                try links.register(.init(target: .init(nodeUUID: worker.workerID, address: "127.0.0.1:4431",
                    serverSHA256: session.worker.certificateSHA256), authority: authority, session: session),
                    repository: ClusterWorkerRemovalRepository(store: controlStore))
                let preview = try await admission.preview(project: project, node: worker.workerID, output: .json, subject: subject)
                XCTAssertEqual(preview.exitCode, 0, preview.standardOutput)
                let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(preview.standardOutput.utf8)) as? [String: Any])
                let confirmation = try XCTUnwrap(raw["drainPlanSHA256"] as? String)
                let route = try CLIControlRoute.classify(arguments: [
                    "node", "drain", worker.workerID.uuidString, "--project", project.uuidString, "--confirm-plan", confirmation, "--json",
                ]).withAuthorizationScope(.init(projectIdentifier: project.uuidString.lowercased(),
                    resourceIdentifier: worker.workerID.uuidString.lowercased()))
                let request = ControlRequestEnvelope(requestID: "planned-two-node-drain", operation: route.operation,
                    timeoutMilliseconds: 30_000, body: route.requestBody())
                let authorizer = DaemonClusterInitialUpAuthorization(store: controlStore,
                    rbac: RBACAuthorizationEngine(repository: controlStore.rbac), admission: AdmissionPolicyEngine(repository: controlStore.admission))
                let caller = ClusterLifecycleCaller(request: request, actor: LocalSubject(
                    identifier: subject, userID: 501, codeIdentityHash: String(repeating: "a", count: 40)))
                let fence = try authorizer.drainFence(project: project, node: worker.workerID, digest: confirmation, caller: caller)
                let interrupted = try await admission.confirm(project: project, node: worker.workerID, digest: confirmation,
                    output: .json, operatorFence: fence)
                XCTAssertNotEqual(interrupted.exitCode, 0, interrupted.standardOutput)
                let pending = try XCTUnwrap(journal.loadDrain(project: project, confirmation: confirmation, authority: authority))
                let target = try XCTUnwrap(pending.reservation.destinations.first)
                XCTAssertEqual(target.node, control)
                XCTAssertNil(target.serverSHA256)
                XCTAssertFalse(pending.sourceStopped)
                XCTAssertThrowsError(try journal.requireControlAssignment(binding: target.binding,
                    operation: pending.reservation.destinationOperation, authority: authority, manifestPath: manifestFile.path))
                let earlyActions = try await node.runtime.recordedActions()
                XCTAssertTrue(earlyActions.isEmpty)
                let reopened = SQLiteStateStore(configuration: controlStore.configuration)
                let resumed = DaemonClusterDrainAdmission(store: reopened, links: links, controlEnvironment: { _ in environment })
                let result = try await resumed.confirm(project: project, node: worker.workerID, digest: confirmation, output: .json, operatorFence: fence)
                XCTAssertEqual(result.exitCode, 0, result.standardOutput)
                let replay = try await resumed.confirm(project: project, node: worker.workerID, digest: confirmation, output: .json, operatorFence: fence)
                XCTAssertEqual(replay.standardOutput, result.standardOutput)
                let promoted = try XCTUnwrap(ClusterInitialUpJournal(store: reopened).load(project: project))
                XCTAssertEqual(promoted.operationUUID, pending.reservation.destinationOperation)
                XCTAssertEqual(promoted.assignments, [control: target.binding])
                XCTAssertEqual(promoted.options.controlManifestPath, manifestFile.path)
            }
            XCTAssertEqual(attempts.withLock { Set($0).count }, 1)
            XCTAssertEqual(attempts.withLock { $0.count }, 2)
            let actions = try await node.runtime.recordedActions()
            XCTAssertEqual(actions.map(\.kind), ["create", "start"])
            return
        }
        let current = try XCTUnwrap(journal.load(project: project))
        _ = try XCTUnwrap(journal.replacementLoss(current, source: worker.workerID, authority: authority), "Source heartbeat must be past the grace period.")
        let reserved = try await admission.reserveAutomaticReplacement(project: project, authority: authority)
        _ = try XCTUnwrap(reserved)
        let replacement = DaemonClusterAutomaticReplacement(store: controlStore, links: links, controlEnvironment: { _ in environment })
        _ = try await replacement.recover(after: nil)
        let persisted = try XCTUnwrap(journal.loadReplacement(project: project, authority: authority))
        XCTAssertTrue(persisted.destinationsExecuted)
        XCTAssertEqual(persisted.reservation.destinations.map(\.node), [control])
        XCTAssertNil(persisted.reservation.destinations[0].serverSHA256)
        let placements = try ClusterSupersededStopPlan.placementMap(persisted.inputs, project: project)
        XCTAssertEqual(placements.replicas.first { $0.serviceName == "queue" }, originalQueue)
        XCTAssertEqual(placements.replicas.first { $0.serviceName == "web" }, .init(serviceName: "web", replicaIndex: 0, nodeUUID: control, epoch: 2))
        XCTAssertEqual(try journal.load(project: project)?.operationUUID, originalOperation)

        let reopened = SQLiteStateStore(configuration: controlStore.configuration)
        let resumed = DaemonClusterAutomaticReplacement(store: reopened, links: links, controlEnvironment: { _ in environment })
        _ = try await resumed.recover(after: nil)
        let stopDigest = String(repeating: "e", count: 64)
        let stops = Mutex(0)
        try await worker.withSession(workerStore: workerStore, planSlice: { request, _ in
            XCTAssertEqual(request.command, .stop)
            XCTAssertEqual(request.supersededStop?.predecessor, binding)
            XCTAssertEqual(request.supersededStop?.previousOperationUUID, originalOperation)
            let offer = try XCTUnwrap(request.offer)
            XCTAssertEqual(offer.generation, 2)
            XCTAssertNotEqual(offer.fencingToken, binding.fencingToken)
            let offered = try ClusterSupersededStopPlan.placementMap(offer.inputs, project: project)
            XCTAssertEqual(offered.replicas, placements.replicas)
            return stopDigest
        }, executeSlice: { request, confirmation, _, authorize in
            try authorize()
            XCTAssertEqual(confirmation, stopDigest)
            stops.withLock { $0 += 1 }
            return .init(status: .succeeded, operationUUID: request.operationUUID, nodePlanSHA256: confirmation)
        }, pressureProbe: ReplacementTestPressure()) { session, timeout in
            let report = try await session.readCompatibleCapacity(timeout: timeout)
            try roster.recordWorkerReport(report, authenticatedWorker: .init(clusterUUID: authority.clusterUUID,
                nodeUUID: worker.workerID, certificateGeneration: authority.authorityGeneration,
                authoritySHA256: session.worker.authorityCertificateSHA256, presentedLeaf: .server(session.worker.certificateSHA256)),
                authority: authority)
            try links.register(.init(target: .init(nodeUUID: worker.workerID, address: "127.0.0.1:4431",
                serverSHA256: session.worker.certificateSHA256), authority: authority, session: session),
                repository: ClusterWorkerRemovalRepository(store: reopened))
            _ = try await resumed.recover(after: nil)
            _ = try await resumed.recover(after: nil)
        }
        XCTAssertEqual(stops.withLock { $0 }, 1)
        XCTAssertNil(try journal.loadReplacement(project: project, authority: authority))
        let promoted = try XCTUnwrap(journal.load(project: project))
        XCTAssertEqual(promoted.operationUUID, persisted.reservation.destinationOperation)
        XCTAssertEqual(promoted.assignments[worker.workerID]?.generation, 2)
        XCTAssertEqual(promoted.assignments[control], persisted.reservation.destinations[0].binding)
        XCTAssertEqual(try ClusterSupersededStopPlan.placementMap(promoted.inputs, project: project).replicas, placements.replicas)
        let actions = try await node.runtime.recordedActions()
        XCTAssertEqual(actions.map(\.service), ["web", "web"])
        XCTAssertEqual(actions.map(\.kind), ["create", "start"])
    }
#endif

    func testIsolatedDestinationStartsAndFencesReturningSourceAcrossLostReceipts() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let control = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        let sourceStore = SQLiteStateStore(path: root.appendingPathComponent("source.sqlite").path)
        let destinationStore = SQLiteStateStore(path: root.appendingPathComponent("destination.sqlite").path)
        for store in [control, sourceStore, destinationStore] { try store.migrate() }
        let workers = try MeasuredWorkerLink.makeWorkers(controlStore: control, count: 2)
        let source = workers[0]
        let destination = workers[1]
        let authority = source.authority
        let journal = ClusterInitialUpJournal(store: control)
        let roster = ClusterNodeRepository(store: control)
        let removals = ClusterWorkerRemovalRepository(store: control)
        let links = DaemonClusterControlLinks()
        let project = UUID()
        let previousOperation = UUID()
        let destinationDigest = String(repeating: "d", count: 64)
        let stopDigest = String(repeating: "e", count: 64)
        let stamp = ISO8601DateFormatter().string(from: Date())
        try control.controlIdentities.bootstrap(.init(subjectID: "operator", userID: 501,
            codeIdentity: .init(teamIdentifier: "TESTTEAM01", signingIdentifier: "hostwright-replacement-fixture",
                               codeDirectoryHash: String(repeating: "a", count: 40), validationMode: .installedRequirement),
            declaredBySubjectID: "operator", declaredAt: stamp, updatedAt: stamp))
        try control.rbac.bootstrapDefaultRolesAndOwner(subjectID: "operator", timestamp: stamp)
        let identity = try XCTUnwrap(control.controlIdentities.loadIdentity("operator"))
        let generation = identity.generation
        let policy = ClusterAutoReplacementPolicy(store: control)
        let portable = ClusterReplicaPlacement(serviceName: "web", replicaIndex: 0, nodeUUID: source.workerID, epoch: 1)
        let protected = ClusterReplicaPlacement(serviceName: "queue", replicaIndex: 0, nodeUUID: source.workerID, epoch: 1)
        let original = ClusterPlacementMap(projectUUID: project, replicas: [portable, protected])
        let manifest = try ManifestValidator.validated("""
            version: 3
            project: isolation-rehearsal
            volumes:
              queue-data: {capacity: 1MiB}
            services:
              web:
                image: local/web:latest
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
              queue:
                image: local/queue:latest
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
                volumes: ["queue-data:/var/lib/queue"]
            """)
        let inputs = try ClusterAssignmentRecoveryInputs(
            canonicalManifest: ManifestCanonicalEncoder.encode(manifest),
            canonicalPlacementMapJSON: String(decoding: ControlPlaneCanonicalJSON.encode(original), as: UTF8.self)
        )
        let predecessor = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: project, generation: 1,
            fencingToken: UUID(), inputs: inputs).confirmed(nodePlanSHA256: String(repeating: "a", count: 64))
        let sourceReport = try await source.ingestMeasurement(from: sourceStore, into: roster)
        let sourceNode = try XCTUnwrap(roster.load(nameOrUUID: source.workerID.uuidString))
        let placementPin = ClusterNodeRepository.PlacementPin(name: sourceNode.name,
            metadataDigest: try XCTUnwrap(sourceNode.placementMetadataDigest()), report: sourceReport)
        _ = try journal.begin(
            operation: previousOperation, project: project, planSHA256: predecessor.nodePlanSHA256, inputs: inputs,
            options: .init(authority: authority, subject: "operator", timeoutSeconds: 5, parallelism: 1),
            assignments: [source.workerID: predecessor], placementPins: [source.workerID: placementPin], authority: authority
        )
        try journal.record(operation: previousOperation, project: project, node: source.workerID,
                           outcome: .init(status: .executed), authority: authority)
        let olderRelease = HostwrightIdentity.version == "0.0.1" ? "0.0.2" : "0.0.1"
        _ = try await source.ingestMeasurement(from: sourceStore, into: roster, capacityReport: {
            let current = try ClusterControlCapacitySampler(store: sourceStore).measure(nodeID: source.workerID)
            return try .init(capacity: current.capacity, pressure: current.pressure, productVersion: olderRelease)
        })
        try policy.setEnabled(true, authority: authority, subject: "operator", generation: generation)
        let afterGrace = Date().addingTimeInterval(180)
        XCTAssertEqual(try roster.load(nameOrUUID: source.workerID.uuidString, now: afterGrace)?.condition, "VersionSkew")
        let assigned = try XCTUnwrap(journal.load(project: project))
        XCTAssertNil(try journal.replacementLoss(assigned, source: source.workerID, authority: authority, now: afterGrace))
        try policy.setEnabled(false, authority: authority, subject: "operator", generation: generation)

        let archived = UUID()
        let historicalPlacement = ClusterPlacementMap(projectUUID: project, replicas: [
            .init(serviceName: "web", replicaIndex: 0, nodeUUID: destination.workerID, epoch: 1), protected
        ])
        let historicalInputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: inputs.canonicalManifest,
            canonicalPlacementMapJSON: String(decoding: ControlPlaneCanonicalJSON.encode(historicalPlacement), as: UTF8.self))
        let historicalBinding = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: project, generation: 1, fencingToken: UUID(),
            inputs: historicalInputs).confirmed(nodePlanSHA256: destinationDigest)
        try control.withValidatedConnection { connection in
            try connection.transaction {
                try connection.run("""
                    INSERT INTO cluster_operation_groups (cluster_operation_uuid, project_uuid, cluster_plan_sha256, direction,
                        lifecycle_command, canonical_manifest, placement_map_json, execution_options_json, node_outcomes_json)
                    SELECT ?, project_uuid, cluster_plan_sha256, direction, lifecycle_command, canonical_manifest, ?,
                        json_set(execution_options_json, '$.initialUpVersion', 2), '{}'
                    FROM cluster_operation_groups WHERE cluster_operation_uuid = ?
                    """, bindings: [.text(archived.uuidString.lowercased()), .text(historicalInputs.canonicalPlacementMapJSON),
                                    .text(previousOperation.uuidString.lowercased())])
                try ClusterInitialUpJournal.insertDrainAssignment(historicalBinding, node: destination.workerID, operation: archived,
                                                                   status: .executed, on: connection)
                try connection.run("""
                    INSERT INTO cluster_superseded_stops (operation_uuid, source_node_uuid, project_uuid, assignment_uuid, generation,
                        fencing_token, manifest_sha256, placement_map_sha256, reservation_json, stop_plan_sha256, state)
                    VALUES (?, ?, ?, ?, 2, ?, ?, ?, '{}', ?, 'completed')
                    """, bindings: [
                        .text(archived.uuidString.lowercased()), .text(destination.workerID.uuidString.lowercased()),
                        .text(project.uuidString.lowercased()), .text(UUID().uuidString.lowercased()), .text(UUID().uuidString.lowercased()),
                        .text(historicalInputs.manifestSHA256), .text(historicalInputs.placementMapSHA256), .text(stopDigest)
                    ])
            }
        }
        XCTAssertEqual(try journal.nextAssignmentGeneration(project: project, node: destination.workerID, authority: authority), 3)
        try control.withValidatedConnection {
            try $0.run("""
                INSERT INTO cluster_recovery_generation_floors (node_uuid, project_uuid, generation, fencing_token)
                VALUES (?, ?, 3, ?)
                """, bindings: [.text(destination.workerID.uuidString.lowercased()), .text(project.uuidString.lowercased()),
                                .text(UUID().uuidString.lowercased())])
        }
        let starts = Mutex<[ClusterWorkerPlanSliceRequest]>([])
        let stops = Mutex<[ClusterWorkerPlanSliceRequest]>([])
        let stopPlans = Mutex(0)
        let destinationReady = Mutex(false)
        let destinationResourceObserved = Mutex(true)
        let readinessQueries = Mutex<Int64>(0)
        func reopened() -> SQLiteStateStore { SQLiteStateStore(configuration: control.configuration) }
        func replacementStatus() throws -> [String: Any] {
            let route = try CLIControlRoute.classify(arguments: ["node", "drain", source.workerID.uuidString, "--project",
                                                                  project.uuidString, "--replacement-plan", "--json"])
            XCTAssertFalse(route.mutating)
            let request = ControlRequestEnvelope(protocolRevision: .current, requestID: UUID().uuidString.lowercased(),
                operation: route.operation, timeoutMilliseconds: 5_000, body: route.requestBody())
            let service = DaemonClusterAutomaticReplacement(store: reopened(), links: links)
            var environment = CLIEnvironment.live
            environment.clusterWorkerRemovals = removals
            environment.clusterReplacementStatus = { try service.status(project: $0, source: $1, output: $2) }
            let prepared = try XCTUnwrap(CLIControlCommandExecutor.prepare(request: request, environment: environment))
            let subject = LocalSubject(identifier: identity.subjectID, userID: identity.userID, codeIdentityHash: identity.codeIdentity.codeDirectoryHash)
            XCTAssertEqual(try RBACAuthorizationEngine(repository: control.rbac).authorize(
                subject: subject, request: prepared.request, at: Date()).effect, .allow)
            let result = try CLIControlResultContract.result(from: CLIControlCommandExecutor.execute(prepared: prepared))
            XCTAssertEqual(result.exitCode, 0, result.standardError)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.standardOutput.utf8)) as? [String: Any])
        }
        let originalWebInstance = UUID()
        let originalQueueInstance = UUID()
        let replacementWebInstance = UUID()
        let queuePlacement = try XCTUnwrap(UUID(uuidString: protected.placementID(projectUUID: project)))
        @Sendable func snapshot(
            _ request: ClusterWorkerReadinessCollection, using instances: (ClusterDependencyTarget) -> UUID
        ) -> [ClusterReplicaObservation] {
            let timestamp = Int64(Date().timeIntervalSince1970 * 1_000)
            return request.targets.map {
                ClusterReplicaObservation(target: $0, observation: .init(
                    lifecycle: .running, resourceUUID: $0.placementID, health: .init(availability: .notConfigured),
                    observedAtMilliseconds: timestamp, runtimeInstanceUUID: instances($0)
                ))
            }
        }
        func projectStatus(offset: Int = 0) throws -> [String: Any] {
            let route = try CLIControlRoute.classify(arguments: ["status", "--cluster", "--project", project.uuidString,
                                                                  "--from-replica", String(offset), "--json"])
            XCTAssertFalse(route.mutating)
            XCTAssertEqual(route.authorizationScope.projectIdentifier, project.uuidString.lowercased())
            let request = ControlRequestEnvelope(protocolRevision: .current, requestID: UUID().uuidString.lowercased(),
                operation: route.operation, timeoutMilliseconds: 10_000, body: route.requestBody())
            let service = DaemonClusterProjectStatus(store: reopened(), links: links, auditRecorder: controlAudit)
            let rbac = RBACAuthorizationEngine(repository: control.rbac)
            let authorizer = DaemonClusterInitialUpAuthorization(store: control, rbac: rbac,
                admission: AdmissionPolicyEngine(repository: control.admission))
            let subject = LocalSubject(identifier: identity.subjectID, userID: identity.userID, codeIdentityHash: identity.codeIdentity.codeDirectoryHash)
            var environment = CLIEnvironment.live.authorizingClusterLifecycle(as: subject.identifier, caller: .init(request: request, actor: subject))
            environment.clusterProjectStatus = { options, caller in
                try await service.run(options, subject: caller.actor.identifier, authorize: authorizer.projectStatusFence(options, caller: caller))
            }
            let prepared = try XCTUnwrap(CLIControlCommandExecutor.prepare(request: request, environment: environment))
            XCTAssertEqual(try rbac.authorize(subject: subject, request: prepared.request, at: Date()).effect, .allow)
            let result = try CLIControlResultContract.result(from: CLIControlCommandExecutor.execute(prepared: prepared))
            XCTAssertEqual(result.exitCode, 0, result.standardError)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.standardOutput.utf8)) as? [String: Any])
        }
        let controlAudit = TamperEvidentAuditTrail(store: control, keyStore: InMemoryAuditSigningKeyStore())
        let sourceAudit = TamperEvidentAuditTrail(store: sourceStore, keyStore: InMemoryAuditSigningKeyStore())
        func replicaLogs(_ service: String) throws -> CLIRunResult {
            let route = try CLIControlRoute.classify(arguments: ["logs", service, "--cluster", "--project", project.uuidString,
                                                                  "--tail", "1", "--json"])
            let request = ControlRequestEnvelope(protocolRevision: .current, requestID: UUID().uuidString.lowercased(),
                operation: route.operation, timeoutMilliseconds: 5_000, body: route.requestBody())
            let rbac = RBACAuthorizationEngine(repository: control.rbac)
            let authorizer = DaemonClusterInitialUpAuthorization(store: control, rbac: rbac,
                admission: AdmissionPolicyEngine(repository: control.admission))
            let reader = DaemonClusterReplicaLogs(store: reopened(), links: links, authorization: authorizer, audit: controlAudit)
            let subject = LocalSubject(identifier: identity.subjectID, userID: identity.userID, codeIdentityHash: identity.codeIdentity.codeDirectoryHash)
            var environment = CLIEnvironment.live.authorizingClusterLifecycle(as: subject.identifier, caller: .init(request: request, actor: subject))
            environment.clusterReplicaLogScope = { try reader.scope($0) }
            environment.readClusterReplicaLogs = { try await reader.read($0, caller: $1) }
            let command = try XCTUnwrap(CLIControlCommandExecutor.prepare(request: request, environment: environment))
            return try CLIControlResultContract.result(from: CLIControlCommandExecutor.execute(prepared: command))
        }
        func statusReplica(_ report: [String: Any], _ service: String) throws -> [String: Any] {
            let replicas = try XCTUnwrap(report["replicas"] as? [[String: Any]])
            return try XCTUnwrap(replicas.first { $0["service"] as? String == service })
        }
        func instance(_ replica: [String: Any]) -> UUID? {
            ((replica["observation"] as? [String: Any])?["runtimeInstanceUUID"] as? String).flatMap(UUID.init(uuidString:))
        }
        @Sendable func verifyMap(_ offer: ClusterAssignmentOffer) throws {
            let map = try JSONDecoder().decode(ClusterPlacementMap.self, from: Data(offer.inputs.canonicalPlacementMapJSON.utf8))
            XCTAssertEqual(map.replicas.first { $0.serviceName == "queue" }, protected)
            XCTAssertEqual(map.replicas.first { $0.serviceName == "web" },
                           ClusterReplicaPlacement(serviceName: "web", replicaIndex: 0, nodeUUID: destination.workerID, epoch: 2))
        }
        func register(_ worker: MeasuredWorkerLink, _ session: ClusterEnrolledHeartbeat.ControlSession, timeout: Duration) async throws {
            let report = try await session.readCompatibleCapacity(timeout: timeout)
            try roster.recordWorkerReport(report, authenticatedWorker: .init(
                clusterUUID: authority.clusterUUID, nodeUUID: worker.workerID, certificateGeneration: authority.authorityGeneration,
                authoritySHA256: session.worker.authorityCertificateSHA256, presentedLeaf: .server(session.worker.certificateSHA256)
            ), authority: authority)
            try links.register(.init(target: .init(nodeUUID: worker.workerID, address: "127.0.0.1:4431",
                serverSHA256: session.worker.certificateSHA256), authority: authority, session: session), repository: removals)
        }

        let before = try await source.withSession(workerStore: sourceStore, observeReplicas: { request, _ in
            XCTAssertEqual(request.binding, predecessor)
            XCTAssertEqual(request.operationUUID, previousOperation)
            return snapshot(request) { $0.placementID == queuePlacement ? originalQueueInstance : originalWebInstance }
        }, workerExecutionAudit: sourceAudit) { sourceSession, timeout in
            try await register(source, sourceSession, timeout: timeout)
            let before = try projectStatus()
            XCTAssertEqual(instance(try statusReplica(before, "web")), originalWebInstance)
            XCTAssertEqual(instance(try statusReplica(before, "queue")), originalQueueInstance)
            return before
        }
        links.discard(try XCTUnwrap(links.link(for: source.workerID)))
        let oldHeartbeat = Int64(Date().timeIntervalSince1970 * 1_000) - 125_000
        try control.withValidatedConnection {
            try $0.run("UPDATE cluster_nodes SET last_heartbeat_at_ms = ? WHERE node_uuid = ?",
                       bindings: [.int64(oldHeartbeat), .text(source.workerID.uuidString.lowercased())])
        }

        let disconnected = try projectStatus()
        let lastKnown = try statusReplica(disconnected, "web")
        XCTAssertEqual(lastKnown["observationStatus"] as? String, "last-known")
        XCTAssertEqual(instance(lastKnown), originalWebInstance)
        let firstSample = try XCTUnwrap(try statusReplica(before, "web")["observation"] as? [String: Any])
        let cachedSample = try XCTUnwrap(lastKnown["observation"] as? [String: Any])
        XCTAssertEqual(cachedSample["observedAtMilliseconds"] as? Int64, firstSample["observedAtMilliseconds"] as? Int64)
        func auditRecords(_ trail: TamperEvidentAuditTrail) throws -> [AuditRecord] {
            let export = try trail.exportVerified()
            XCTAssertEqual(try TamperEvidentAuditTrail.verifyExport(export).health, .healthy)
            return try JSONDecoder().decode(AuditExportBundle.self, from: export).records.map(\.record)
        }
        let controlStatusAudit = try auditRecords(controlAudit)
        let workerStatusAudit = try auditRecords(sourceAudit)
        XCTAssertEqual(controlStatusAudit.map(\.reasonCode), ["cluster.status.observe.issued", "cluster.status.observe.observed"])
        XCTAssertEqual(workerStatusAudit.map(\.reasonCode), ["cluster.status.observe.accepted", "cluster.status.observe.observed"])
        XCTAssertEqual(Set(controlStatusAudit.compactMap(\.operationRef)), [previousOperation.uuidString.lowercased()])
        XCTAssertEqual(controlStatusAudit.map(\.requestID), workerStatusAudit.map(\.requestID))
        XCTAssertEqual(controlStatusAudit.map(\.payloadDigest), workerStatusAudit.map(\.payloadDigest))

        try await destination.withSession(workerStore: destinationStore, planSlice: { request, _ in
            XCTAssertEqual(request.command, .up)
            XCTAssertEqual(request.assignmentGenerations, [source.workerID: 2, destination.workerID: 4])
            try verifyMap(XCTUnwrap(request.offer))
            return destinationDigest
        }, executeSlice: { request, digest, _, authorize in
            try authorize()
            XCTAssertEqual(request.assignmentGenerations, [source.workerID: 2, destination.workerID: 4])
            XCTAssertEqual(digest, destinationDigest)
            XCTAssertNil(links.link(for: source.workerID))
            let attempt = starts.withLock { attempts in attempts.append(request); return attempts.count }
            if attempt == 1 { throw LostReceipt.expected }
            try policy.setEnabled(false, authority: authority, subject: "operator", generation: generation)
            return .init(status: .alreadySucceeded, operationUUID: request.operationUUID, nodePlanSHA256: digest)
        }, collectReadiness: { request, _ in
            let sequence = readinessQueries.withLock { $0 += 1; return $0 }
            XCTAssertEqual(request.binding.assignmentUUID, starts.withLock { $0.last?.offer?.assignmentUUID })
            XCTAssertEqual(request.operationUUID, starts.withLock { $0.last?.operationUUID })
            XCTAssertEqual(request.targets.count, 1)
            XCTAssertEqual(request.targets.first?.placementEpoch, 2)
            let now = Int64(Date().timeIntervalSince1970 * 1_000)
            let hasResource = destinationResourceObserved.withLock { $0 }
            return request.targets.map {
                ClusterDependencyFact(clusterOperationUUID: request.operationUUID, target: $0, sequence: sequence,
                    state: destinationReady.withLock { $0 ? .ready : .started }, observedAtMilliseconds: now,
                    resourceUUID: hasResource ? $0.placementID : nil, restartVerified: nil)
            }
        }, observeReplicas: { request, _ in
            XCTAssertEqual(request.binding.assignmentUUID, starts.withLock { $0.last?.offer?.assignmentUUID })
            XCTAssertEqual(request.operationUUID, starts.withLock { $0.last?.operationUUID })
            return snapshot(request) { _ in replacementWebInstance }
        }, readReplicaLogs: { query, _, requireLive in
            try requireLive()
            XCTAssertEqual(query.target.operationUUID, starts.withLock { $0.last?.operationUUID })
            XCTAssertEqual(query.target.binding.assignmentUUID, starts.withLock { $0.last?.offer?.assignmentUUID })
            XCTAssertEqual(query.target.targetNodeUUID, destination.workerID)
            XCTAssertEqual(query.target.targets.map(\.placementEpoch), [2])
            XCTAssertEqual(query.target.targets.map(\.assignmentGeneration), [4])
            XCTAssertEqual(query.lineLimit, 1)
            return .tail(try ClusterReplicaLogTail(lineLimit: 1, raw: "replacement web ready\n"))
        }, pressureProbe: ReplacementTestPressure()) { session, timeout in
            try await register(destination, session, timeout: timeout)
            let controller = DaemonClusterAutomaticReplacement(store: control, links: links)
            _ = try await controller.recover(after: nil)
            XCTAssertNil(try journal.loadReplacement(project: project, authority: authority))
            XCTAssertTrue(starts.withLock { $0.isEmpty })
            try policy.setEnabled(true, authority: authority, subject: "operator", generation: generation)
            _ = try await controller.recover(after: nil)
            let saved = try XCTUnwrap(journal.loadReplacement(project: project, authority: authority))
            XCTAssertFalse(saved.destinationsExecuted)
            XCTAssertNil(saved.sourceStopSHA256)
            XCTAssertEqual(starts.withLock { $0.count }, 1)
            let occupied = try journal.placementUsage(on: [source.workerID, destination.workerID], excluding: UUID(), authority: authority)
            XCTAssertEqual(Set(occupied.flatMap(\.nodes)), [source.workerID, destination.workerID])

            try policy.setEnabled(false, authority: authority, subject: "operator", generation: generation)
            let recovery = DaemonClusterAutomaticReplacement(store: reopened(), links: links)
            _ = try await recovery.recover(after: nil)
            XCTAssertEqual(starts.withLock { $0.count }, 1)
            try policy.setEnabled(true, authority: authority, subject: "operator", generation: generation)
            _ = try await recovery.recover(after: nil)
            XCTAssertFalse(try policy.enabled(authority: authority))
            XCTAssertTrue(try XCTUnwrap(journal.loadReplacement(project: project, authority: authority)).destinationsExecuted)
            let pendingReceipt = try replacementStatus()
            XCTAssertEqual(pendingReceipt["status"] as? String, "pending")
            XCTAssertEqual(pendingReceipt["sourceStopStatus"] as? String, "pending")
            XCTAssertEqual(pendingReceipt["nodeOutcomes"] as? [String: String], [destination.workerID.uuidString.lowercased(): "executed"])
            XCTAssertEqual(starts.withLock { $0.map(\.operationUUID) }, [saved.reservation.destinationOperation, saved.reservation.destinationOperation])
            XCTAssertEqual(starts.withLock { $0.first?.offer }, starts.withLock { $0.last?.offer })
            XCTAssertEqual(try journal.load(project: project)?.operationUUID, previousOperation)
            let during = try projectStatus()
            XCTAssertEqual(during["kind"] as? String, "status.cluster.project")
            XCTAssertEqual((during["operationUUID"] as? String).flatMap(UUID.init(uuidString:)), saved.reservation.destinationOperation)
            let frozen = try statusReplica(during, "queue")
            XCTAssertEqual(frozen["assignmentGeneration"] as? Int, 1)
            XCTAssertEqual(frozen["assignmentOutcome"] as? String, "unreachable")
            XCTAssertEqual(frozen["observationStatus"] as? String, "unavailable")
            XCTAssertTrue(frozen["observation"] is NSNull)
            XCTAssertEqual(instance(try statusReplica(during, "web")), replacementWebInstance)
            let tail = try replicaLogs("web")
            XCTAssertEqual(tail.exitCode, 0, tail.standardError)
            let page = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(tail.standardOutput.utf8)) as? [String: Any])
            XCTAssertEqual((page["nodeUUID"] as? String).flatMap(UUID.init(uuidString:)), destination.workerID)
            XCTAssertEqual((page["operationUUID"] as? String).flatMap(UUID.init(uuidString:)), saved.reservation.destinationOperation)
            XCTAssertEqual(page["placementID"] as? String, try statusReplica(during, "web")["placementID"] as? String)
            XCTAssertEqual(page["text"] as? String, "replacement web ready\n")
            let unavailable = try replicaLogs("queue")
            XCTAssertNotEqual(unavailable.exitCode, 0)
            XCTAssertEqual(unavailable.standardOutput, "")
            XCTAssertTrue(unavailable.standardError.contains("no verified current assignment"), unavailable.standardError)
            let offset = try projectStatus(offset: 1)
            XCTAssertEqual((offset["replicas"] as? [[String: Any]])?.count, 1)
            XCTAssertEqual(instance(try statusReplica(offset, "web")), replacementWebInstance)

            try await source.withSession(workerStore: sourceStore, planSlice: { request, _ in
                XCTAssertEqual(request.command, .stop)
                XCTAssertEqual(request.supersededStop?.predecessor, predecessor)
                let offer = try XCTUnwrap(request.offer)
                XCTAssertEqual(offer.generation, 2)
                XCTAssertNotEqual(offer.fencingToken, predecessor.fencingToken)
                try verifyMap(offer)
                stopPlans.withLock { $0 += 1 }
                return stopDigest
            }, executeSlice: { request, digest, _, authorize in
                try authorize()
                XCTAssertEqual(digest, stopDigest)
                let attempt = stops.withLock { attempts in attempts.append(request); return attempts.count }
                if attempt == 1 {
                    return .init(status: .safeHold, operationUUID: request.operationUUID, nodePlanSHA256: digest)
                }
                if attempt == 2 { throw LostReceipt.expected }
                return .init(status: .alreadySucceeded, operationUUID: request.operationUUID, nodePlanSHA256: digest)
            }, observeReplicas: { request, _ in
                XCTAssertEqual(request.binding.generation, 2)
                XCTAssertEqual(request.operationUUID, saved.reservation.destinationOperation)
                XCTAssertEqual(request.targets.map(\.placementID), [queuePlacement])
                return snapshot(request) { _ in originalQueueInstance }
            }) { returned, timeout in
                try await register(source, returned, timeout: timeout)
                _ = try await recovery.recover(after: nil)
                XCTAssertEqual(try journal.loadReplacement(project: project, authority: authority)?.sourceStopSHA256, stopDigest)
                XCTAssertTrue(stops.withLock { $0.isEmpty })
                destinationReady.withLock { $0 = true }
                destinationResourceObserved.withLock { $0 = false }
                _ = try await recovery.recover(after: nil)
                XCTAssertTrue(stops.withLock { $0.isEmpty })
                destinationResourceObserved.withLock { $0 = true }
                _ = try await recovery.recover(after: nil)
                XCTAssertEqual(stops.withLock { $0.count }, 1)
                XCTAssertEqual(try journal.load(project: project)?.operationUUID, previousOperation)
                XCTAssertEqual(try journal.loadReplacement(project: project, authority: authority)?.sourceStopSHA256, stopDigest)
                _ = try await DaemonClusterAutomaticReplacement(store: reopened(), links: links).recover(after: nil)
                XCTAssertEqual(stops.withLock { $0.count }, 2)
                XCTAssertNotNil(try journal.loadReplacement(project: project, authority: authority))
                _ = try await recovery.recover(after: nil)
                _ = try await recovery.recover(after: nil)
                let after = try projectStatus()
                XCTAssertEqual((after["operationUUID"] as? String).flatMap(UUID.init(uuidString:)), saved.reservation.destinationOperation)
                let queue = try statusReplica(after, "queue")
                XCTAssertEqual(instance(queue), originalQueueInstance)
                XCTAssertEqual(queue["assignmentGeneration"] as? Int, 2)
                XCTAssertEqual(instance(try statusReplica(after, "web")), replacementWebInstance)
            }
            links.discard(try XCTUnwrap(links.link(for: source.workerID)))
            let retained = try statusReplica(projectStatus(), "queue")
            XCTAssertEqual(retained["observationStatus"] as? String, "last-known")
            XCTAssertEqual(instance(retained), originalQueueInstance)
            try control.withValidatedConnection {
                try $0.run("UPDATE cluster_nodes SET server_certificate_sha256 = ? WHERE node_uuid = ?",
                    bindings: [.text(String(repeating: "f", count: 64)), .text(source.workerID.uuidString.lowercased())])
            }
            let retired = try statusReplica(projectStatus(), "queue")
            XCTAssertEqual(retired["observationStatus"] as? String, "unavailable")
            XCTAssertTrue(retired["observation"] is NSNull)
            let deployed = try XCTUnwrap(journal.load(project: project))
            XCTAssertEqual(deployed.operationUUID, saved.reservation.destinationOperation)
            XCTAssertEqual(deployed.assignments[source.workerID]?.generation, 2)
            XCTAssertEqual(deployed.assignments[destination.workerID]?.generation, 4)
            XCTAssertTrue(deployed.outcomes.values.allSatisfy { $0.status == .executed })
            XCTAssertEqual(stopPlans.withLock { $0 }, 1)
            XCTAssertEqual(readinessQueries.withLock { $0 }, 5)
            XCTAssertEqual(stops.withLock { $0.count }, 3)
            XCTAssertEqual(stops.withLock { Set($0.compactMap(\.offer?.assignmentUUID)).count }, 1)
            XCTAssertEqual(stops.withLock { Set($0.compactMap(\.offer?.fencingToken)).count }, 1)
            XCTAssertEqual(starts.withLock { $0.count }, 2)
            XCTAssertNil(try journal.loadReplacement(project: project, authority: authority))
            XCTAssertFalse(try journal.hasUnsettledDisruptions(project: project))
            let verifiedReceipt = try replacementStatus()
            XCTAssertEqual(verifiedReceipt["kind"] as? String, "node.replacement.status")
            XCTAssertEqual(verifiedReceipt["status"] as? String, "completed")
            XCTAssertEqual(verifiedReceipt["sourceStopStatus"] as? String, "verified")
            XCTAssertEqual((verifiedReceipt["baseOperationUUID"] as? String).flatMap(UUID.init(uuidString:)), previousOperation)
            XCTAssertEqual((verifiedReceipt["operationUUID"] as? String).flatMap(UUID.init(uuidString:)), deployed.operationUUID)
            XCTAssertEqual(verifiedReceipt["nodeOutcomes"] as? [String: String], [destination.workerID.uuidString.lowercased(): "executed"])
            let stop = try XCTUnwrap(verifiedReceipt["isolatedSourceStop"] as? [String: Any])
            XCTAssertEqual(stop["previousGeneration"] as? Int, 1)
            XCTAssertEqual(stop["fenceGeneration"] as? Int, 2)
            XCTAssertEqual(stop["planSHA256"] as? String, stopDigest)
        }
    }

    private enum LostReceipt: Error { case expected }
}

private struct ReplacementTestPressure: HostPressureProbe {
    func sample(at observationTime: Date) -> HostPressureSample { HostPressureSample(observedAt: observationTime) }
}
