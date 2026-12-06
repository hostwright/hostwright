import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightCommandTransport
import HostwrightControlPlane
import HostwrightCore
import HostwrightManifest
import HostwrightPolicy
import HostwrightReconciler
import Synchronization
import XCTest

@testable import HostwrightDaemon
@testable import HostwrightState

final class DaemonClusterDrainAdmissionTests: XCTestCase {
    func testDrainPreviewRequiresFreshReadinessFromTheSurvivingWorker() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hostwright-drain-admission-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let control = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        let sourceStore = SQLiteStateStore(path: root.appendingPathComponent("source.sqlite").path)
        let survivorStore = SQLiteStateStore(path: root.appendingPathComponent("survivor.sqlite").path)
        for store in [control, sourceStore, survivorStore] { try store.migrate() }
        let workers = try MeasuredWorkerLink.makeWorkers(controlStore: control, count: 2)
        let source = workers[0]
        let survivor = workers[1]
        let project = UUID()
        let operation = UUID()
        let manifest = try ManifestValidator.validated("""
            version: 3
            project: drain-admission
            services:
              web:
                image: local/web:latest
                replicas: 2
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
                scheduling:
                  disruption: {minAvailable: 1}
            """)
        let replicas = workers.enumerated().map {
            ClusterReplicaPlacement(serviceName: "web", replicaIndex: $0.offset, nodeUUID: $0.element.workerID, epoch: 1)
        }
        let placement = ClusterPlacementMap(projectUUID: project, replicas: replicas)
        let inputs = try ClusterAssignmentRecoveryInputs(
            canonicalManifest: ManifestCanonicalEncoder.encode(manifest),
            canonicalPlacementMapJSON: String(decoding: ControlPlaneCanonicalJSON.encode(placement), as: UTF8.self)
        )
        let plan = String(repeating: "a", count: 64)
        let assignments = try Dictionary(uniqueKeysWithValues: workers.map {
            ($0.workerID, try ClusterAssignmentOffer(
                assignmentUUID: UUID(), projectUUID: project, generation: 1, fencingToken: UUID(), inputs: inputs
            ).confirmed(nodePlanSHA256: plan))
        })
        let journal = ClusterInitialUpJournal(store: control)
        let roster = ClusterNodeRepository(store: control)
        let authorityRepository = ClusterWorkerRemovalRepository(store: control)
        let links = DaemonClusterControlLinks()
        let drain = DaemonClusterDrainAdmission(store: control, links: links)
        let readiness = Mutex<(state: ClusterDependencyState, age: Int64)>((.started, 0))
        let observations = Mutex(0)
        let owner = "drain-admission-owner"
        let identityHash = String(repeating: "a", count: 40)
        let stamp = ISO8601DateFormatter().string(from: Date())
        try control.controlIdentities.bootstrap(.init(
            subjectID: owner, userID: 501,
            codeIdentity: .init(teamIdentifier: "TESTTEAM01", signingIdentifier: "hostwright-drain-fixture",
                                codeDirectoryHash: identityHash, validationMode: .installedRequirement),
            declaredBySubjectID: owner, declaredAt: stamp, updatedAt: stamp
        ))
        try control.rbac.bootstrapDefaultRolesAndOwner(subjectID: owner, timestamp: stamp)
        let subject = LocalSubject(identifier: owner, userID: 501, codeIdentityHash: identityHash)

        func register(
            _ worker: MeasuredWorkerLink, session: ClusterEnrolledHeartbeat.ControlSession, timeout: Duration
        ) async throws -> ClusterNodeRepository.PlacementPin {
            let received = try await session.readCompatibleCapacity(timeout: timeout)
            try roster.recordWorkerReport(received, authenticatedWorker: .init(
                clusterUUID: source.authority.clusterUUID, nodeUUID: worker.workerID,
                certificateGeneration: source.authority.authorityGeneration, authoritySHA256: session.worker.authorityCertificateSHA256,
                presentedLeaf: .server(session.worker.certificateSHA256)
            ), authority: source.authority)
            try links.register(.init(
                target: .init(nodeUUID: worker.workerID, address: "127.0.0.1:4431", serverSHA256: session.worker.certificateSHA256),
                authority: source.authority, session: session
            ), repository: authorityRepository)
            let node = try XCTUnwrap(roster.load(nameOrUUID: worker.workerID.uuidString))
            return .init(name: node.name, metadataDigest: try XCTUnwrap(node.placementMetadataDigest()), report: received)
        }

        try await source.withSession(workerStore: sourceStore) { sourceSession, sourceTimeout in
            let sourcePin = try await register(source, session: sourceSession, timeout: sourceTimeout)
            try await survivor.withSession(workerStore: survivorStore, collectReadiness: { request, _ in
                XCTAssertEqual(request.operationUUID, operation)
                XCTAssertEqual(request.binding, assignments[survivor.workerID])
                XCTAssertEqual(request.targets.count, 1)
                XCTAssertEqual(request.targets.first?.placementID.uuidString.lowercased(), replicas[1].placementID(projectUUID: project))
                let sequence = observations.withLock { $0 += 1; return $0 }
                let sample = readiness.withLock { $0 }
                let now = Int64(Date().timeIntervalSince1970 * 1_000)
                return request.targets.map {
                    ClusterDependencyFact(
                        clusterOperationUUID: operation, target: $0, sequence: Int64(sequence), state: sample.state,
                        observedAtMilliseconds: now - sample.age, resourceUUID: $0.placementID, restartVerified: nil
                    )
                }
            }) { survivorSession, survivorTimeout in
                let survivorPin = try await register(survivor, session: survivorSession, timeout: survivorTimeout)
                func recordDeployment(
                    _ operation: UUID, project: UUID, inputs: ClusterAssignmentRecoveryInputs,
                    assignments: [UUID: ClusterAssignmentBinding]
                ) throws {
                    _ = try journal.begin(
                        operation: operation, project: project, planSHA256: plan, inputs: inputs,
                        options: .init(authority: source.authority, subject: owner, timeoutSeconds: 30, parallelism: 1),
                        assignments: assignments, placementPins: [source.workerID: sourcePin, survivor.workerID: survivorPin],
                        authority: source.authority
                    )
                    for worker in workers {
                        try journal.record(operation: operation, project: project, node: worker.workerID,
                                           outcome: .init(status: .executed, result: "succeeded"), authority: source.authority)
                    }
                }
                try recordDeployment(operation, project: project, inputs: inputs, assignments: assignments)
                let saved = try journal.load(project: project)
                let protectedProject = UUID()
                var protectedManifest = manifest
                protectedManifest.services[0].secretEnv["API_TOKEN"] = try .init(service: "hostwright.test", account: "preview-fixture")
                let protectedPlacement = ClusterPlacementMap(projectUUID: protectedProject, replicas: replicas)
                let protectedInputs = try ClusterAssignmentRecoveryInputs(
                    canonicalManifest: ManifestCanonicalEncoder.encode(protectedManifest),
                    canonicalPlacementMapJSON: String(decoding: ControlPlaneCanonicalJSON.encode(protectedPlacement), as: UTF8.self)
                )
                let protectedAssignments = try assignments.mapValues { _ in
                    try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: protectedProject,
                                               generation: 1, fencingToken: UUID(), inputs: protectedInputs).confirmed(nodePlanSHA256: plan)
                }
                try recordDeployment(UUID(), project: protectedProject, inputs: protectedInputs, assignments: protectedAssignments)
                do {
                    _ = try await drain.preview(project: project, node: source.workerID, output: .text)
                    XCTFail("Preview must require the selected worker to be cordoned.")
                } catch let diagnostic as HostwrightDiagnostic {
                    XCTAssertEqual(diagnostic.code, .daemonConflict)
                }
                XCTAssertEqual(observations.withLock { $0 }, 0)
                try roster.metadata.setCordoned(true, to: source.workerID)

                let stateful = try await drain.preview(project: protectedProject, node: source.workerID, output: .text)
                XCTAssertEqual(stateful.exitCode, 1)
                XCTAssertTrue(stateful.standardOutput.contains("Held web because it uses storage, credentials, or host access tied to its node"))
                XCTAssertEqual(observations.withLock { $0 }, 0)

                let held = try await drain.preview(project: project, node: source.workerID, output: .text)
                XCTAssertEqual(held.exitCode, 1)
                XCTAssertTrue(held.standardOutput.contains("0 surviving replicas are ready and 1 are required"))
                readiness.withLock { $0 = (.ready, 60_000) }
                let stale = try await drain.preview(project: project, node: source.workerID, output: .text)
                XCTAssertEqual(stale.exitCode, 1)
                readiness.withLock { $0 = (.ready, 0) }
                let admitted = try await drain.preview(project: project, node: source.workerID, output: .text)
                XCTAssertEqual(admitted.exitCode, 0)
                XCTAssertTrue(admitted.standardOutput.contains("Budget permits draining web[0]"))
                XCTAssertEqual(observations.withLock { $0 }, 3)
                XCTAssertEqual(try journal.load(project: project), saved)

                var environment = CLIEnvironment.live
                environment.clusterWorkerRemovals = authorityRepository
                environment.previewClusterDrain = { project, node, output in
                    try await drain.preview(project: project, node: node, output: output)
                }
                let arguments = ["node", "drain", source.workerID.uuidString, "--project", project.uuidString, "--dry-run", "--json"]
                let route = try CLIControlRoute.classify(arguments: arguments)
                XCTAssertFalse(route.mutating)
                let request = ControlRequestEnvelope(requestID: "drain-preview", operation: route.operation, timeoutMilliseconds: 5_000, body: route.requestBody())
                let prepared = try XCTUnwrap(CLIControlCommandExecutor.prepare(request: request, environment: environment))
                XCTAssertEqual(prepared.route.authorizationScope.projectIdentifier, project.uuidString.lowercased())
                XCTAssertEqual(prepared.route.authorizationScope.resourceIdentifier, source.workerID.uuidString.lowercased())
                XCTAssertEqual(try RBACAuthorizationEngine(repository: control.rbac).authorize(subject: subject, request: prepared.request, at: Date()).effect, .allow)
                let response = try CLIControlResultContract.result(from: CLIControlCommandExecutor.execute(prepared: prepared))
                XCTAssertEqual(response.exitCode, 0)
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(response.standardOutput.utf8)) as? [String: Any])
                XCTAssertEqual(body["kind"] as? String, "node.drain.preview")
                XCTAssertEqual((body["admitted"] as? [[String: Any]])?.count, 1)
                let forgedRoute = route.withAuthorizationScope(.init(projectIdentifier: project.uuidString.lowercased(),
                                                                    resourceIdentifier: survivor.workerID.uuidString.lowercased()))
                let forged = ControlRequestEnvelope(requestID: "forged-drain-scope", operation: route.operation, timeoutMilliseconds: 5_000, body: forgedRoute.requestBody())
                XCTAssertThrowsError(try CLIControlCommandExecutor.prepare(request: forged, environment: environment))

                try control.withValidatedConnection {
                    try $0.run("""
                        INSERT INTO cluster_disruption_permits
                            (permit_uuid, cluster_operation_uuid, placement_id, mode, reserved_at_ms)
                        VALUES (?, ?, ?, 'rollout', 1)
                        """, bindings: [.text(UUID().uuidString.lowercased()), .text(operation.uuidString.lowercased()),
                                        .text(replicas[1].placementID(projectUUID: project))])
                }
                do {
                    _ = try await drain.preview(project: project, node: source.workerID, output: .text)
                    XCTFail("A reserved rollout permit must hold drain admission.")
                } catch let diagnostic as HostwrightDiagnostic {
                    XCTAssertTrue(diagnostic.message.contains("unsettled disruption"))
                }
                XCTAssertEqual(observations.withLock { $0 }, 4)
                XCTAssertEqual(try journal.load(project: project), saved)
            }
        }
    }
}
