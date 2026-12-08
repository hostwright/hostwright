import Foundation
import HostwrightCLI
@testable import HostwrightCluster
import HostwrightCommandTransport
import HostwrightControlPlane
import HostwrightCore
import HostwrightManifest
import HostwrightPolicy
import HostwrightReconciler
import Synchronization
import XCTest
@testable import HostwrightDaemon
@testable import HostwrightRuntime
@testable import HostwrightState

final class DaemonClusterReplicaLogsTests: XCTestCase {
    func testReplicaReadRepliesRejectAMatchingRequestWithTheWrongOperation() throws {
        let project = UUID()
        let node = UUID()
        let digest = String(repeating: "a", count: 64)
        let binding = try ClusterAssignmentBinding(assignmentUUID: UUID(), projectUUID: project, generation: 1,
            fencingToken: UUID(), manifestSHA256: digest, placementMapSHA256: digest, nodePlanSHA256: digest)
        let target = try ClusterDependencyTarget(projectUUID: project, nodeUUID: node, placementID: UUID(),
            placementEpoch: 1, assignmentGeneration: 1)
        let request = ClusterWorkerReadinessCollection(targetNodeUUID: node, operationUUID: UUID(), binding: binding, targets: [target])
        let wrongOperation = UUID()
        let logs = ClusterWorkerReplicaLogsWire.Envelope(requestUUID: request.requestUUID,
            clusterOperationUUID: wrongOperation, read: .exactRedactionUnavailable)
        let status = ClusterWorkerReplicaObservationWire.Reply(requestUUID: request.requestUUID,
            clusterOperationUUID: wrongOperation, samples: [.init(target: target, observation: nil)])
        XCTAssertThrowsError(try logs.validate(for: .init(target: request, lineLimit: 20))) {
            XCTAssertEqual($0 as? ClusterEnrolledLinkError, .invalidHandshake)
        }
        XCTAssertThrowsError(try status.validate(for: request)) {
            XCTAssertEqual($0 as? ClusterEnrolledLinkError, .invalidHandshake)
        }
    }

    func testStatusReadinessAndGenerationCheckBothPeersAfterTheirFinalAuditWrite() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let control = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        let workerStore = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        try control.migrate()
        try workerStore.migrate()
        let worker = try MeasuredWorkerLink(controlStore: control)
        let project = UUID()
        let digest = String(repeating: "a", count: 64)
        let binding = try ClusterAssignmentBinding(assignmentUUID: UUID(), projectUUID: project, generation: 1,
            fencingToken: UUID(), manifestSHA256: digest, placementMapSHA256: digest, nodePlanSHA256: digest)
        let target = try ClusterDependencyTarget(projectUUID: project, nodeUUID: worker.workerID, placementID: UUID(),
            placementEpoch: 1, assignmentGeneration: 1)
        let dependency = try ClusterDependencyTarget(projectUUID: project, nodeUUID: worker.authority.controlNodeUUID, placementID: UUID(),
            placementEpoch: 1, assignmentGeneration: 1)
        let operation = UUID()
        let unassignedProject = UUID()
        let retained = try ClusterWorkerAcceptedGeneration(
            projectUUID: project, assignmentUUID: binding.assignmentUUID, generation: binding.generation,
            fencingToken: binding.fencingToken, operationUUID: operation, nodePlanSHA256: digest, recoveryGroupUUID: nil
        )
        let controlCurrent = Mutex(true)
        let workerCurrent = Mutex(true)
        let fenceWorkerOnAudit = Mutex(false)
        let controlFences = Mutex<Set<String>>([])
        let workerFences = Mutex<Set<String>>([])
        let outcomes: Set<String> = ["cluster.status.observe.observed", "cluster.readiness.collect.collected",
                                     "cluster.readiness.deliver.delivered", "cluster.assignment.generation.observed",
                                     "cluster.assignment.generation.absent"]
        let controlOutcomes = outcomes.union(["cluster.readiness.gateway-update.acknowledged"])
        let workerOutcomes = outcomes.union(["cluster.readiness.gateway-update.applied"])
        let controlAudit = ClusterReadAuditHook(
            trail: TamperEvidentAuditTrail(store: control, keyStore: InMemoryAuditSigningKeyStore())
        ) { event in
            if controlOutcomes.contains(event.reasonCode) {
                controlFences.withLock { _ = $0.insert(event.reasonCode) }
                controlCurrent.withLock { $0 = false }
            }
        }
        let workerAudit = ClusterReadAuditHook(
            trail: TamperEvidentAuditTrail(store: workerStore, keyStore: InMemoryAuditSigningKeyStore())
        ) { event in
            if workerOutcomes.contains(event.reasonCode), fenceWorkerOnAudit.withLock({ $0 }) {
                workerFences.withLock { _ = $0.insert(event.reasonCode) }
                workerCurrent.withLock { $0 = false }
            }
        }
        enum Exchange: String, CaseIterable {
            case status, collect, deliver, gatewayUpdate, absentGeneration, retainedGeneration
        }

        for exchange in Exchange.allCases {
            controlCurrent.withLock { $0 = true }
            workerCurrent.withLock { $0 = true }
            fenceWorkerOnAudit.withLock { $0 = false }
            try await worker.withTransport(workerStore: workerStore, deliverReadiness: { _, _ in }, collectReadiness: { request, _ in
                request.targets.map { .init(clusterOperationUUID: request.operationUUID, target: $0, sequence: 1, state: .ready,
                                           observedAtMilliseconds: 1, resourceUUID: $0.placementID, restartVerified: nil) }
            }, observeReplicas: { request, _ in
                request.targets.map { .init(target: $0, observation: nil) }
            }, acceptedGeneration: { request, _ in
                request.projectUUID == project ? retained : nil
            }, gatewayReadiness: { _, _, _, authorize in try authorize() },
               workerExecutionAudit: workerAudit, workerCredentialIsCurrent: { workerCurrent.withLock { $0 } }) { session, timeout, _, _ in
                func run(_ recorder: (any ControlSecurityAuditRecording)?, _ authorize: @escaping @Sendable () throws -> Void) async throws {
                    let request = ClusterWorkerReadinessCollection(targetNodeUUID: worker.workerID, operationUUID: operation,
                                                                   binding: binding, targets: [target])
                    switch exchange {
                    case .status:
                        let samples = try await session.observeReplicas(request, timeout: timeout, recorder: recorder,
                                                                        subject: "owner", authorize: authorize)
                        XCTAssertEqual(samples.map(\.target), [target])
                    case .collect:
                        let facts = try await session.collectReadiness(request, timeout: timeout, recorder: recorder,
                                                                       subject: "owner", authorize: authorize)
                        XCTAssertEqual(facts.map(\.state), [.ready])
                    case .deliver:
                        let fact = ClusterDependencyFact(clusterOperationUUID: operation, target: dependency, sequence: 1, state: .ready,
                                                         observedAtMilliseconds: 1, resourceUUID: dependency.placementID, restartVerified: nil)
                        let delivery = ClusterWorkerReadinessDelivery(targetNodeUUID: worker.workerID, operationUUID: operation,
                                                                      binding: binding, facts: [fact])
                        try await session.deliverReadiness(delivery, timeout: timeout, recorder: recorder, subject: "owner", authorize: authorize)
                    case .gatewayUpdate:
                        let update = ClusterGatewayReadinessUpdate(targetNodeUUID: worker.workerID, operationUUID: operation,
                            binding: binding, sequence: 1, validForMilliseconds: 1_000, placements: [target.placementID])
                        try await session.publishGatewayReadiness(update, timeout: timeout, recorder: recorder, subject: "owner", authorize: authorize)
                    case .absentGeneration, .retainedGeneration:
                        let requestedProject = exchange == .absentGeneration ? unassignedProject : project
                        let query = ClusterWorkerGenerationRequest(targetNodeUUID: worker.workerID, projectUUID: requestedProject,
                                                                   clusterOperationUUID: operation)
                        let generation = try await session.acceptedGeneration(query, timeout: timeout, recorder: recorder,
                                                                              subject: "owner", authorize: authorize)
                        XCTAssertEqual(generation, exchange == .absentGeneration ? nil : retained)
                    }
                }

                try await run(nil, {})
                do {
                    try await run(controlAudit) {
                        guard controlCurrent.withLock({ $0 }) else { throw ClusterEnrolledLinkError.unauthorizedPeer }
                    }
                    XCTFail("Control completed \(exchange.rawValue) after the final audit revoked authorization")
                } catch {
                    XCTAssertEqual(error as? ClusterEnrolledLinkError, .unauthorizedPeer)
                }
                XCTAssertFalse(controlCurrent.withLock { $0 })

                fenceWorkerOnAudit.withLock { $0 = true }
                do {
                    try await run(nil, {})
                    XCTFail("Worker replied to \(exchange.rawValue) after the final audit revoked authorization")
                } catch {
                    XCTAssertFalse(workerCurrent.withLock { $0 })
                }
            }
        }
        XCTAssertEqual(controlFences.withLock { $0 }, controlOutcomes)
        XCTAssertEqual(workerFences.withLock { $0 }, workerOutcomes)
    }

    func testLogTailUsesTheAuthorizedPlacementAndIsAuditedOnBothEnds() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let control = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        let spool = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        try control.migrate()
        try spool.migrate()
        let worker = try MeasuredWorkerLink(controlStore: control)
        let authority = worker.authority
        let roster = ClusterNodeRepository(store: control)
        let report = try await worker.ingestMeasurement(from: spool, into: roster)
        let enrolledNode = try XCTUnwrap(roster.load(nameOrUUID: worker.workerID.uuidString))
        let pin = ClusterNodeRepository.PlacementPin(name: enrolledNode.name,
            metadataDigest: try XCTUnwrap(enrolledNode.placementMetadataDigest()), report: report)
        let project = UUID()
        let operation = UUID()
        let web = ClusterReplicaPlacement(serviceName: "web", replicaIndex: 0, nodeUUID: worker.workerID, epoch: 4)
        let secret = ClusterReplicaPlacement(serviceName: "protected", replicaIndex: 0, nodeUUID: worker.workerID, epoch: 2)
        let map = ClusterPlacementMap(projectUUID: project, replicas: [web, secret])
        let inputs = try ClusterAssignmentRecoveryInputs(
            canonicalManifest: ManifestCanonicalEncoder.encode(ManifestValidator.validated("""
                version: 3
                project: remote-logs
                services:
                  web:
                    image: local/web:latest
                    resources:
                      requests: {cpus: 1, memory: 256MiB}
                      limits: {cpus: 1, memory: 256MiB}
                  protected:
                    image: local/web:latest
                    resources:
                      requests: {cpus: 1, memory: 256MiB}
                      limits: {cpus: 1, memory: 256MiB}
                    secretEnv:
                      API_TOKEN: keychain://hostwright.tests/logs-unavailable
                """)),
            canonicalPlacementMapJSON: String(decoding: ControlPlaneCanonicalJSON.encode(map), as: UTF8.self)
        )
        let binding = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: project, generation: 1,
            fencingToken: UUID(), inputs: inputs).confirmed(nodePlanSHA256: String(repeating: "a", count: 64))
        let journal = ClusterInitialUpJournal(store: control)
        let stamp = ISO8601DateFormatter().string(from: Date())
        let hash = String(repeating: "b", count: 40)
        let subject = LocalSubject(identifier: "owner", userID: 501, codeIdentityHash: hash)
        try control.controlIdentities.bootstrap(.init(subjectID: subject.identifier, userID: subject.userID,
            codeIdentity: .init(teamIdentifier: "TESTTEAM01", signingIdentifier: "hostwright-logs-fixture",
                                codeDirectoryHash: hash, validationMode: .installedRequirement),
            declaredBySubjectID: subject.identifier, declaredAt: stamp, updatedAt: stamp))
        try control.rbac.bootstrapDefaultRolesAndOwner(subjectID: subject.identifier, timestamp: stamp)
        _ = try journal.begin(operation: operation, project: project, planSHA256: binding.nodePlanSHA256, inputs: inputs,
            options: .init(authority: authority, subject: subject.identifier, timeoutSeconds: 5, parallelism: 1),
            assignments: [worker.workerID: binding], placementPins: [worker.workerID: pin], authority: authority)
        try journal.record(operation: operation, project: project, node: worker.workerID, outcome: .init(status: .executed),
                           authority: authority)
        let links = DaemonClusterControlLinks()
        let controllerAudit = TamperEvidentAuditTrail(store: control, keyStore: InMemoryAuditSigningKeyStore())
        let workerAudit = TamperEvidentAuditTrail(store: spool, keyStore: InMemoryAuditSigningKeyStore())
        let rbac = RBACAuthorizationEngine(repository: control.rbac)
        let authorization = DaemonClusterInitialUpAuthorization(store: control, rbac: rbac,
            admission: AdmissionPolicyEngine(repository: control.admission))
        let retireOperatorOnIssue = Mutex(false)
        let cancelOnIssue = Mutex(false)
        @Sendable func retireOperator() throws {
            try control.withValidatedConnection { connection in
                try connection.run("UPDATE peer_identities SET generation = generation + 1 WHERE subject_id = ?",
                                   bindings: [.text(subject.identifier)])
            }
        }
        let issueAudit = ClusterReadAuditHook(trail: controllerAudit) { event in
            guard event.reasonCode == "cluster.logs.issued" else { return }
            if retireOperatorOnIssue.withLock({ $0 }) { try retireOperator() }
            if cancelOnIssue.withLock({ $0 }) { withUnsafeCurrentTask { $0?.cancel() } }
        }
        let logs = DaemonClusterReplicaLogs(store: control, links: links, authorization: authorization, audit: issueAudit)
        let webID = web.placementID(projectUUID: project)
        let secretID = secret.placementID(projectUUID: project)
        let retireOperatorOnReply = Mutex(false)
        @Sendable func respond(
            _ query: ClusterWorkerReplicaLogsQuery, _ handoff: ClusterSessionHandoff, _ requireLive: @escaping @Sendable () throws -> Void
        ) throws -> ClusterReplicaLogRead {
            try requireLive()
            XCTAssertEqual(handoff.nodeID, ClusterNodeID(uuid: authority.controlNodeUUID))
            XCTAssertEqual(query.target.binding, binding)
            XCTAssertEqual(query.target.operationUUID, operation)
            XCTAssertEqual(query.target.targetNodeUUID, worker.workerID)
            XCTAssertEqual(query.lineLimit, 2)
            let target = try XCTUnwrap(query.target.targets.first)
            XCTAssertEqual(target.projectUUID, project)
            let placement = target.placementID.uuidString.lowercased()
            XCTAssertTrue([webID, secretID].contains(placement))
            XCTAssertEqual(target.placementEpoch, placement == webID ? 4 : 2)
            let result: ClusterReplicaLogRead = placement == webID
                ? .tail(try ClusterReplicaLogTail(lineLimit: 2, raw: "before\n{\"token\":\"test-fixture-token\"}\nservice ready\n"))
                : .exactRedactionUnavailable
            let entry = try DaemonClusterReplicaAudit(query)
            try entry.record(.accepted, subject: authority.controlNodeUUID.uuidString.lowercased(), using: workerAudit)
            try entry.record(.init(result), subject: authority.controlNodeUUID.uuidString.lowercased(), using: workerAudit)
            if retireOperatorOnReply.withLock({ $0 }) { try retireOperator() }
            return result
        }

        try await worker.withSession(workerStore: spool, readReplicaLogs: respond, executeReplica: { query, handoff, requireLive in
            try requireLive()
            XCTAssertEqual(handoff.nodeID, ClusterNodeID(uuid: authority.controlNodeUUID))
            XCTAssertEqual(query.target.targets.first?.placementID.uuidString.lowercased(), webID)
            XCTAssertEqual(query.target.binding, binding)
            XCTAssertEqual(query.arguments, ["/bin/echo", "S7 fixture argument"])
            let entry = try DaemonClusterReplicaAudit(query)
            let subject = authority.controlNodeUUID.uuidString.lowercased()
            try entry.record(.accepted, subject: subject, using: workerAudit)
            try requireLive()
            try entry.record(.succeeded, subject: subject, using: workerAudit)
            return RuntimeReplicaExecResult(exitCode: 0, standardOutput: "fixture output\n", standardError: "", truncated: false)
        }) { session, _ in
            let link = DaemonClusterControlLinks.Link(target: .init(nodeUUID: worker.workerID, address: "127.0.0.1:4431",
                serverSHA256: session.worker.certificateSHA256), authority: authority, session: session)
            try links.register(link, repository: ClusterWorkerRemovalRepository(store: control))
            func prepare(_ service: String, forged: Bool = false) throws -> CLIControlPreparedCommand {
                var route = try CLIControlRoute.classify(arguments: ["logs", service, "--cluster", "--project", project.uuidString,
                                                                       "--tail", "2", "--json"])
                XCTAssertFalse(route.mutating)
                if forged {
                    route = route.withAuthorizationScope(.init(projectIdentifier: project.uuidString.lowercased(),
                                                                resourceIdentifier: UUID().uuidString.lowercased()))
                }
                let request = ControlRequestEnvelope(protocolRevision: .current, requestID: UUID().uuidString.lowercased(),
                    operation: route.operation, timeoutMilliseconds: 5_000, body: route.requestBody())
                var environment = CLIEnvironment.live.authorizingClusterLifecycle(as: subject.identifier, caller: .init(request: request, actor: subject))
                environment.clusterReplicaLogScope = { try logs.scope($0) }
                environment.readClusterReplicaLogs = { try await logs.read($0, caller: $1) }
                let prepared = try CLIControlCommandExecutor.prepare(request: request, environment: environment)
                return try XCTUnwrap(prepared)
            }

            XCTAssertThrowsError(try prepare("web", forged: true)) {
                XCTAssertEqual(($0 as? HostwrightDiagnostic)?.code, .controlAPIInvalid)
            }
            let prepared = try prepare("web")
            XCTAssertEqual(prepared.route.authorizationScope.resourceIdentifier, webID)
            XCTAssertEqual(try rbac.authorize(subject: subject, request: prepared.request, authoritativeProjectIdentifier: project.uuidString.lowercased(),
                                              authoritativeResourceIdentifier: webID, at: Date()).effect, .allow)
            XCTAssertThrowsError(try rbac.authorize(subject: subject, request: prepared.request,
                authoritativeProjectIdentifier: project.uuidString.lowercased(), authoritativeResourceIdentifier: secretID, at: Date())) {
                XCTAssertEqual($0 as? RBACAuthorizationError, .invalidTarget)
            }
            let response = try CLIControlResultContract.result(from: CLIControlCommandExecutor.execute(prepared: prepared))
            XCTAssertEqual(response.exitCode, 0, response.standardError)
            let page = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(response.standardOutput.utf8)) as? [String: Any])
            XCTAssertEqual((page["placementID"] as? String)?.lowercased(), webID)
            XCTAssertEqual(page["truncated"] as? Bool, true)
            XCTAssertTrue((page["text"] as? String)?.contains("service ready") == true)
            XCTAssertFalse(response.standardOutput.contains("test-fixture-token"))

            let refused = try CLIControlResultContract.result(from: CLIControlCommandExecutor.execute(prepared: prepare("protected")))
            XCTAssertNotEqual(refused.exitCode, 0)
            XCTAssertTrue(refused.standardError.contains("exact secret redaction"), refused.standardError)

            let controllerEntries = try auditRecords(controllerAudit)
            let workerEntries = try auditRecords(workerAudit)
            XCTAssertEqual(controllerEntries.map(\.outcome), ["issued", "succeeded", "issued", "refused"])
            XCTAssertEqual(workerEntries.map(\.outcome), ["accepted", "succeeded", "accepted", "refused"])
            XCTAssertEqual(controllerEntries.map(\.payloadDigest), workerEntries.map(\.payloadDigest))
            XCTAssertEqual(controllerEntries.map(\.operationRef), workerEntries.map(\.operationRef))
            XCTAssertEqual(Set(controllerEntries.compactMap(\.operationRef)), [operation.uuidString.lowercased()])
            XCTAssertEqual(controllerEntries.map(\.planRef), workerEntries.map(\.planRef))
            XCTAssertEqual(controllerEntries.first?.requestID, (page["requestUUID"] as? String)?.lowercased())
            for audit in [controllerAudit, workerAudit] {
                let bundle = try JSONDecoder().decode(AuditExportBundle.self, from: audit.exportVerified())
                for entry in bundle.records {
                    let bytes = try XCTUnwrap(Data(base64Encoded: entry.canonicalPreimageBase64))
                    let preimage = String(decoding: bytes, as: UTF8.self)
                    XCTAssertFalse(preimage.contains("service ready"))
                    XCTAssertFalse(preimage.contains("test-fixture-token"))
                }
            }

            let placement = try XCTUnwrap(UUID(uuidString: webID))
            let target = try ClusterDependencyTarget(projectUUID: project, nodeUUID: worker.workerID,
                placementID: placement, placementEpoch: web.epoch, assignmentGeneration: binding.generation)
            let query = ClusterWorkerReplicaLogsQuery(target: .init(
                targetNodeUUID: worker.workerID, operationUUID: operation, binding: binding, targets: [target]
            ), lineLimit: 2)
            let checks = Mutex(0)
            do {
                _ = try await session.readReplicaLogs(query, timeout: .seconds(5)) {
                    let check = checks.withLock { $0 += 1; return $0 }
                    guard check == 1 else { throw ClusterEnrolledLinkError.unauthorizedPeer }
                }
                XCTFail("Authorization retired after the marker must refuse the query.")
            } catch let error as ClusterEnrolledLinkError {
                XCTAssertEqual(error, .unauthorizedPeer)
            }
            XCTAssertEqual(checks.withLock { $0 }, 2)
            XCTAssertEqual(try auditRecords(workerAudit).map(\.requestID), workerEntries.map(\.requestID))

            let execRoute = try CLIControlRoute.classify(arguments: ["exec", "web", "--cluster", "--project", project.uuidString,
                "--json", "--", "/bin/echo", "S7 fixture argument"])
            XCTAssertTrue(execRoute.mutating)
            let execRequest = ControlRequestEnvelope(protocolRevision: .current, requestID: UUID().uuidString.lowercased(),
                operation: execRoute.operation, timeoutMilliseconds: 5_000, body: execRoute.requestBody())
            var execEnvironment = CLIEnvironment.live.authorizingClusterLifecycle(as: subject.identifier,
                caller: .init(request: execRequest, actor: subject))
            execEnvironment.clusterReplicaExecScope = { try logs.scope($0) }
            execEnvironment.executeClusterReplica = { try await logs.execute($0, caller: $1) }
            let exec = try XCTUnwrap(CLIControlCommandExecutor.prepare(request: execRequest, environment: execEnvironment))
            let decision = try rbac.authorize(subject: subject, request: exec.request, authoritativeProjectIdentifier: project.uuidString.lowercased(),
                authoritativeResourceIdentifier: webID, at: Date())
            XCTAssertEqual(decision.effect, .allow)
            let execResult = try CLIControlResultContract.result(from: CLIControlCommandExecutor.execute(prepared: exec))
            XCTAssertEqual(execResult.exitCode, 0, execResult.standardError)
            let executed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(execResult.standardOutput.utf8)) as? [String: Any])
            XCTAssertEqual(executed["standardOutput"] as? String, "fixture output\n")
            XCTAssertEqual((executed["operationUUID"] as? String)?.lowercased(), operation.uuidString.lowercased())
            XCTAssertEqual((executed["placementID"] as? String)?.lowercased(), webID)
            let execAudits = try [controllerAudit, workerAudit].map { trail in
                let bundle = try JSONDecoder().decode(AuditExportBundle.self, from: trail.exportVerified())
                for row in bundle.records {
                    let bytes = try XCTUnwrap(Data(base64Encoded: row.canonicalPreimageBase64))
                    XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("S7 fixture argument"))
                    XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("fixture output"))
                }
                return bundle.records.map(\.record).filter { $0.reasonCode.hasPrefix("cluster.exec.") }
            }
            XCTAssertEqual(execAudits[0].map(\.outcome), ["issued", "succeeded"])
            XCTAssertEqual(execAudits[1].map(\.outcome), ["accepted", "succeeded"])
            XCTAssertEqual(execAudits[0].map(\.payloadDigest), execAudits[1].map(\.payloadDigest))
            XCTAssertEqual(execAudits[0].map(\.requestID), execAudits[1].map(\.requestID))

            guard case .clusterReplicaLogs(let options) = try CLICommand.parse(arguments: prepared.route.arguments) else {
                return XCTFail("Expected the scoped replica log command.")
            }
            cancelOnIssue.withLock { $0 = true }
            let cancelledRead = Task {
                try await StateUpgradeService(store: control).withSerializedLifecycleMutation {
                    try await logs.read(options, caller: .init(request: prepared.request, actor: subject))
                }
            }
            do {
                _ = try await cancelledRead.value
                XCTFail("The cancelled read returned log content.")
            } catch {
                XCTAssertTrue(error is CancellationError)
            }
            cancelOnIssue.withLock { $0 = false }
            let cancelledRecords = try auditRecords(controllerAudit).dropFirst(controllerEntries.count)
            XCTAssertEqual(cancelledRecords.map(\.outcome), ["issued", "failed"])
            XCTAssertEqual(Set(cancelledRecords.compactMap(\.requestID)).count, 1)
            XCTAssertEqual(Set(cancelledRecords.compactMap(\.operationRef)), [operation.uuidString.lowercased()])
            XCTAssertEqual(try auditRecords(workerAudit).map(\.requestID), workerEntries.map(\.requestID))

            retireOperatorOnIssue.withLock { $0 = true }
            let notDispatched = try CLIControlResultContract.result(from: CLIControlCommandExecutor.execute(prepared: prepare("web")))
            XCTAssertNotEqual(notDispatched.exitCode, 0)
            XCTAssertEqual(notDispatched.standardOutput, "")
            XCTAssertEqual(try auditRecords(controllerAudit).suffix(2).map(\.outcome), ["issued", "failed"])
            XCTAssertEqual(try auditRecords(workerAudit).map(\.requestID), workerEntries.map(\.requestID))

            retireOperatorOnIssue.withLock { $0 = false }
            retireOperatorOnReply.withLock { $0 = true }
            let retired = try CLIControlResultContract.result(from: CLIControlCommandExecutor.execute(prepared: prepare("web")))
            XCTAssertNotEqual(retired.exitCode, 0)
            XCTAssertEqual(retired.standardOutput, "")
            XCTAssertEqual(try auditRecords(controllerAudit).suffix(2).map(\.outcome), ["issued", "failed"])
            XCTAssertEqual(try auditRecords(workerAudit).suffix(2).map(\.outcome), ["accepted", "succeeded"])
        }
    }

    private func auditRecords(_ audit: TamperEvidentAuditTrail) throws -> [AuditRecord] {
        let bundle = try JSONDecoder().decode(AuditExportBundle.self, from: audit.exportVerified())
        return bundle.records.map(\.record).filter { $0.reasonCode.hasPrefix("cluster.logs.") }
    }
}

struct ClusterReadAuditHook: ControlSecurityAuditRecording {
    let trail: TamperEvidentAuditTrail
    let onRecord: @Sendable (ControlSecurityAuditEvent) throws -> Void

    func record(_ event: ControlSecurityAuditEvent) throws -> AuditRecord {
        let result = try trail.record(event)
        try onRecord(event)
        return result
    }
}
