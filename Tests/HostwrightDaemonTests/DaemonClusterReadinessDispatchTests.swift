import Foundation
import HostwrightCluster
import HostwrightControlPlane
import HostwrightCore
@testable import HostwrightDaemon
import HostwrightManifest
@testable import HostwrightReconciler
@testable import HostwrightState
import Synchronization
import XCTest

final class DaemonClusterReadinessDispatchTests: XCTestCase {
    func testClusterUpRelaysDependenciesInBothDirectionsAcrossControlBoundary() async throws {
        try await exerciseMixedDependencyChain(retireSource: false)
    }

    func testControlWaitDoesNotApplyAfterItsWorkerEvidenceSourceRetires() async throws {
        try await exerciseMixedDependencyChain(retireSource: true)
    }

    private func exerciseMixedDependencyChain(retireSource: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-control-chain-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        let workerStore = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        try store.migrate()
        try workerStore.migrate()
        let worker = try MeasuredWorkerLink(controlStore: store)
        let authority = worker.authority
        let control = authority.controlNodeUUID
        let links = DaemonClusterControlLinks()
        let repository = ClusterWorkerRemovalRepository(store: store)
        let dispatch = DaemonClusterWorkerLifecycleDispatch(repository: repository, links: links)
        let project = UUID()
        let operation = UUID()
        let workerHash = String(repeating: "a", count: 64)
        let manifest = try ManifestValidator.validated("""
            version: 3
            project: mixed-chain
            services:
              db:
                image: local/db:latest
                resources: {requests: {cpus: 1, memory: 256MiB}, limits: {cpus: 1, memory: 256MiB}}
              api:
                image: local/api:latest
                resources: {requests: {cpus: 1, memory: 256MiB}, limits: {cpus: 1, memory: 256MiB}}
                dependsOn: {db: ready}
              web:
                image: local/web:latest
                resources: {requests: {cpus: 1, memory: 256MiB}, limits: {cpus: 1, memory: 256MiB}}
                dependsOn: {api: ready}
            """)
        let db = ClusterReplicaPlacement(serviceName: "db", replicaIndex: 0, nodeUUID: worker.workerID, epoch: 1)
        let api = ClusterReplicaPlacement(serviceName: "api", replicaIndex: 0, nodeUUID: control, epoch: 1)
        let web = ClusterReplicaPlacement(serviceName: "web", replicaIndex: 0, nodeUUID: worker.workerID, epoch: 1)
        let dbID = try XCTUnwrap(UUID(uuidString: db.placementID(projectUUID: project)))
        let apiID = try XCTUnwrap(UUID(uuidString: api.placementID(projectUUID: project)))
        let webID = try XCTUnwrap(UUID(uuidString: web.placementID(projectUUID: project)))
        let placements = ClusterPlacementMap(projectUUID: project, replicas: [db, api, web])
        let inputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: ManifestCanonicalEncoder.encode(manifest),
            canonicalPlacementMapJSON: String(decoding: try ControlPlaneCanonicalJSON.encode(placements), as: UTF8.self))
        let offers = try Dictionary(uniqueKeysWithValues: [worker.workerID, control].map { node in
            (node, try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: project, generation: 1, fencingToken: UUID(), inputs: inputs))
        })
        let controlOffer = try XCTUnwrap(offers[control])
        let graph = try ClusterReplicaActionGraph(manifest: manifest, placements: placements, controlNodeUUID: control)
        let gates = try graph.lifecycleGates(for: control, projectUUID: project, generations: offers.mapValues(\.generation), direction: .start)
        let scope = ClusterLifecyclePlanScope(nodeUUID: control, assignmentGeneration: 1, placementMapSHA256: inputs.placementMapSHA256,
            fencingToken: controlOffer.fencingToken, operationUUID: operation, remoteGates: gates)
        let localPlan = try LifecyclePlan(command: .up, projectID: "project-mixed-chain", projectName: "mixed-chain",
            projectResourceUUID: project.uuidString.lowercased(), projectGeneration: 1, providerID: .appleContainerCLI, providerGeneration: 1,
            manifestSHA256: inputs.manifestSHA256, observationSHA256: workerHash, capabilitySHA256: workerHash, nodes: [], clusterScope: scope)
        let gate = try XCTUnwrap(gates.first)
        let state = Mutex((actions: [String](), delivered: false))
        @Sendable func ready(_ target: ClusterDependencyTarget) -> ClusterDependencyFact {
            ClusterDependencyFact(clusterOperationUUID: operation, target: target, sequence: 1, state: .ready,
                observedAtMilliseconds: Int64(Date().timeIntervalSince1970 * 1000), resourceUUID: target.placementID, restartVerified: nil)
        }
        try await worker.withSession(workerStore: workerStore, planSlice: { _, _ in workerHash }, executeSlice: { request, hash, _, _ in
            state.withLock { state in
                if !state.actions.contains("db") { state.actions.append("db") }
                guard state.delivered else {
                    return .init(status: .interrupted, operationUUID: request.operationUUID, nodePlanSHA256: hash, waitingPlacementID: webID)
                }
                state.actions.append("web")
                return .init(status: .succeeded, operationUUID: request.operationUUID, nodePlanSHA256: hash)
            }
        }, deliverReadiness: { request, _ in
            XCTAssertEqual(request.facts.map(\.target.placementID), [apiID])
            state.withLock { $0.delivered = request.facts.first?.state == .ready }
        }, collectReadiness: { request, _ in
            XCTAssertEqual(request.targets.map(\.placementID), [dbID])
            XCTAssertTrue(state.withLock { $0.actions.contains("db") })
            return request.targets.map(ready)
        }) { session, _ in
            let link = DaemonClusterControlLinks.Link(target: .init(nodeUUID: worker.workerID, address: "127.0.0.1:4431",
                serverSHA256: session.worker.certificateSHA256), authority: authority, session: session)
            try links.register(link, repository: repository)
            let preview = try await dispatch.preview(offers: offers, operationUUID: operation, command: .up, timeoutSeconds: 30, parallelism: 1) { _, _ in localPlan }
            let callbacks = DaemonClusterWorkerLifecycleDispatch.ControlCallbacks(collect: { targets, binding, operation in
                XCTAssertEqual(binding.nodePlanSHA256, localPlan.planSHA256)
                XCTAssertEqual(operation, scope.operationUUID)
                XCTAssertEqual(targets.map(\.placementID), [apiID])
                guard state.withLock({ $0.actions.contains("api") }) else {
                    return targets.map { target in
                        ClusterDependencyFact(clusterOperationUUID: operation, target: target, sequence: 1, state: .unavailable,
                            observedAtMilliseconds: Int64(Date().timeIntervalSince1970 * 1000), resourceUUID: nil, restartVerified: nil)
                    }
                }
                return targets.map(ready)
            }, execute: { _, binding, evidence in
                try evidence.requireScope(scope)
                guard try evidence.matches(gate, operation: operation, now: Date()) else {
                    return .init(status: .interrupted, operationUUID: operation, nodePlanSHA256: binding.nodePlanSHA256, waitingPlacementID: apiID)
                }
                if retireSource { links.discard(link) }
                try evidence.requireCurrent()
                state.withLock { $0.actions.append("api") }
                return .init(status: .succeeded, operationUUID: operation, nodePlanSHA256: binding.nodePlanSHA256)
            })
            let result = try await dispatch.execute(preview, confirmation: preview.commitment.clusterPlanSHA256, control: callbacks)
            XCTAssertEqual(state.withLock { $0.actions }, retireSource ? ["db"] : ["db", "api", "web"])
            XCTAssertEqual(result.filter { $0.result?.status == .succeeded }.count, retireSource ? 0 : 2)
        }
    }

    func testClusterUpRefusesRemoteLegacyHealthBeforeWorkerPlanning() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-remote-health-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        try store.migrate()
        let workers = try MeasuredWorkerLink.makeWorkers(controlStore: store, count: 2)
        let project = UUID()
        let placements = ClusterPlacementMap(projectUUID: project, replicas: [
            .init(serviceName: "api", replicaIndex: 0, nodeUUID: workers[0].workerID, epoch: 1),
            .init(serviceName: "web", replicaIndex: 0, nodeUUID: workers[1].workerID, epoch: 1)
        ])
        let manifest = try ManifestValidator.validated("""
            version: 3
            project: legacy-health
            services:
              api:
                image: local/api:latest
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
                health:
                  command: ["/bin/check-ready"]
                  interval: 10s
              web:
                image: local/web:latest
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
                dependsOn: {api: ready}
            """)
        let inputs = try ClusterAssignmentRecoveryInputs(
            canonicalManifest: ManifestCanonicalEncoder.encode(manifest),
            canonicalPlacementMapJSON: String(decoding: ControlPlaneCanonicalJSON.encode(placements), as: UTF8.self)
        )
        let offers = try Dictionary(uniqueKeysWithValues: workers.map {
            ($0.workerID, try ClusterAssignmentOffer(
                assignmentUUID: UUID(), projectUUID: project, generation: 1, fencingToken: UUID(), inputs: inputs
            ))
        })
        let dispatch = DaemonClusterWorkerLifecycleDispatch(
            repository: ClusterWorkerRemovalRepository(store: store), links: DaemonClusterControlLinks()
        )
        do {
            _ = try await dispatch.preview(
                offers: offers, operationUUID: UUID(), command: .up, timeoutSeconds: 30, parallelism: 2
            )
            XCTFail("The remote legacy health dependency must be refused before reaching a worker.")
        } catch {
            XCTAssertEqual(error as? ClusterPlanCommitmentError, .crossNodeDependency(dependent: "web", prerequisite: "api"))
        }
        XCTAssertNil(try ClusterInitialUpJournal(store: store).load(project: project))
    }

    func testConfirmedDependencyChainRevisitsWorkersAndRestoresExactWait() async throws {
        try await exerciseDependencyChain(retireAtDispatch: false)
    }

    func testRetiredDependencyCannotReleasePreviouslyDeliveredReadinessAtDispatch() async throws {
        try await exerciseDependencyChain(retireAtDispatch: true)
    }

    private func exerciseDependencyChain(retireAtDispatch: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-gate-chain-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        let firstStore = SQLiteStateStore(path: root.appendingPathComponent("first.sqlite").path)
        let secondStore = SQLiteStateStore(path: root.appendingPathComponent("second.sqlite").path)
        try store.migrate()
        try firstStore.migrate()
        try secondStore.migrate()
        let workers = try MeasuredWorkerLink.makeWorkers(controlStore: store, count: 2)
        let first = workers[0]
        let second = workers[1]
        let links = DaemonClusterControlLinks()
        let repository = ClusterWorkerRemovalRepository(store: store)
        let dispatch = DaemonClusterWorkerLifecycleDispatch(repository: repository, links: links)
        let controlAudit = TamperEvidentAuditTrail(store: store, keyStore: InMemoryAuditSigningKeyStore())
        let workerAudit = TamperEvidentAuditTrail(store: firstStore, keyStore: InMemoryAuditSigningKeyStore())
        let subject = "worker-generation-recovery"
        let project = UUID()
        let operation = UUID()
        let firstDigest = String(repeating: "a", count: 64)
        let secondDigest = String(repeating: "b", count: 64)
        let manifest = try ManifestValidator.validated("""
            version: 3
            project: chain
            services:
              db:
                image: local/db:latest
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
              api:
                image: local/api:latest
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
                dependsOn: {db: completed}
                probes:
                  readiness:
                    exec: ["/bin/check-ready"]
              web:
                image: local/web:latest
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
                dependsOn: {api: ready}
            """)
        let db = ClusterReplicaPlacement(serviceName: "db", replicaIndex: 0, nodeUUID: first.workerID, epoch: 1)
        let api = ClusterReplicaPlacement(serviceName: "api", replicaIndex: 0, nodeUUID: second.workerID, epoch: 1)
        let web = ClusterReplicaPlacement(serviceName: "web", replicaIndex: 0, nodeUUID: first.workerID, epoch: 1)
        let dbID = try XCTUnwrap(UUID(uuidString: db.placementID(projectUUID: project)))
        let apiID = try XCTUnwrap(UUID(uuidString: api.placementID(projectUUID: project)))
        let webID = try XCTUnwrap(UUID(uuidString: web.placementID(projectUUID: project)))
        let placement = ClusterPlacementMap(projectUUID: project, replicas: [db, api, web])
        let inputs = try ClusterAssignmentRecoveryInputs(
            canonicalManifest: ManifestCanonicalEncoder.encode(manifest),
            canonicalPlacementMapJSON: String(decoding: ControlPlaneCanonicalJSON.encode(placement), as: UTF8.self)
        )
        let offers = try Dictionary(uniqueKeysWithValues: workers.map { worker in
            (worker.workerID, try ClusterAssignmentOffer(
                assignmentUUID: UUID(), projectUUID: project, generation: 1, fencingToken: UUID(), inputs: inputs
            ))
        })
        let state = Mutex(ExchangeState())
        let enrolled = first.authority
        let workerAuthority = try ClusterWorkerAssignmentAuthority(
            clusterUUID: enrolled.clusterUUID, nodeUUID: first.workerID, controlNodeUUID: enrolled.controlNodeUUID,
            caSHA256: enrolled.authoritySHA256, certificateGeneration: enrolled.authorityGeneration,
            membershipEpoch: enrolled.membershipEpoch, controlRelease: HostwrightIdentity.version,
            expiresAt: Date().addingTimeInterval(90)
        )
        try firstStore.withValidatedConnection {
            try $0.run("""
                INSERT INTO cluster_membership (singleton, cluster_uuid, node_uuid, control_node_uuid, ca_certificate_sha256,
                    certificate_generation, membership_epoch) VALUES (1, ?, ?, ?, ?, ?, ?)
                """, bindings: [.text(enrolled.clusterUUID.uuidString.lowercased()), .text(first.workerID.uuidString.lowercased()),
                    .text(enrolled.controlNodeUUID.uuidString.lowercased()), .text(enrolled.authoritySHA256),
                    .int64(enrolled.authorityGeneration), .int64(enrolled.membershipEpoch)])
        }

        @Sendable func facts(_ request: ClusterWorkerReadinessCollection, placementID: UUID) -> [ClusterDependencyFact] {
            XCTAssertEqual(request.operationUUID, operation)
            XCTAssertEqual(request.targets.map(\.placementID), [placementID])
            XCTAssertEqual(request.binding.assignmentUUID, offers[request.targetNodeUUID]?.assignmentUUID)
            return state.withLock { state in
                state.sequence += 1
                let ready = placementID == dbID ? state.actions.contains("db") : state.apiReady && state.actions.contains("api")
                return request.targets.map { target in
                    ClusterDependencyFact(
                        clusterOperationUUID: operation, target: target, sequence: state.sequence,
                        state: ready ? (placementID == dbID ? .completed : .ready) : .unavailable,
                        observedAtMilliseconds: Int64(Date().timeIntervalSince1970 * 1_000),
                        resourceUUID: ready ? target.placementID : nil, restartVerified: nil
                    )
                }
            }
        }

        func register(_ worker: MeasuredWorkerLink, _ session: ClusterEnrolledHeartbeat.ControlSession) throws {
            try links.register(.init(
                target: .init(nodeUUID: worker.workerID, address: "127.0.0.1:4431", serverSHA256: session.worker.certificateSHA256),
                authority: worker.authority, session: session
            ), repository: repository)
        }

        try await first.withSession(workerStore: firstStore, planSlice: { _, _ in firstDigest }, executeSlice: { request, hash, _, _ in
            XCTAssertEqual(request.operationUUID, operation)
            XCTAssertEqual(hash, firstDigest)
            return state.withLock { state in
                if !state.actions.contains("db") { state.actions.append("db") }
                guard state.received[apiID] == .ready else {
                    return .init(status: .interrupted, operationUUID: operation, nodePlanSHA256: hash, waitingPlacementID: webID)
                }
                state.actions.append("web")
                return .init(status: .succeeded, operationUUID: operation, nodePlanSHA256: hash)
            }
        }, deliverReadiness: { request, _ in
            XCTAssertEqual(request.facts.map(\.target.placementID), [apiID])
            let disconnect = state.withLock { state in
                state.received[apiID] = request.facts.first?.state
                return state.disconnectSourceOnReady && state.received[apiID] == .ready
            }
            if disconnect { links.discardAbsent([first.workerID]) }
        }, collectReadiness: { request, _ in facts(request, placementID: dbID) }, acceptedGeneration: { request, handoff in
            XCTAssertEqual(handoff.nodeID, ClusterNodeID(uuid: enrolled.controlNodeUUID))
            XCTAssertEqual(request.clusterOperationUUID, operation)
            let reopened = SQLiteStateStore(configuration: firstStore.configuration)
            let report = try ClusterWorkerAssignmentJournal(store: reopened).acceptedGeneration(
                project: request.projectUUID, authority: workerAuthority
            )
            guard let report, state.withLock({ $0.reportSuccessor }) else { return report }
            return try ClusterWorkerAcceptedGeneration(
                projectUUID: report.projectUUID, assignmentUUID: UUID(), generation: report.generation + 1,
                fencingToken: UUID(), operationUUID: UUID(), nodePlanSHA256: report.nodePlanSHA256, recoveryGroupUUID: nil
            )
        }, workerExecutionAudit: workerAudit) { firstSession, timeout in
            try register(first, firstSession)
            try await second.withSession(workerStore: secondStore, planSlice: { _, _ in secondDigest }, executeSlice: { request, hash, _, _ in
                XCTAssertEqual(request.operationUUID, operation)
                XCTAssertEqual(hash, secondDigest)
                return state.withLock { state in
                    guard state.received[dbID] == .completed else {
                        return .init(status: .interrupted, operationUUID: operation, nodePlanSHA256: hash, waitingPlacementID: apiID)
                    }
                    state.actions.append("api")
                    return .init(status: .succeeded, operationUUID: operation, nodePlanSHA256: hash)
                }
            }, deliverReadiness: { request, _ in
                XCTAssertEqual(request.facts.map(\.target.placementID), [dbID])
                state.withLock { $0.received[dbID] = request.facts.first?.state }
            }, collectReadiness: { request, _ in facts(request, placementID: apiID) }) { secondSession, _ in
                try register(second, secondSession)
                let preview = try await dispatch.preview(offers: offers, operationUUID: operation, command: .up,
                                                         timeoutSeconds: 30, parallelism: 2)
                XCTAssertEqual(preview.commitment.crossNodeDependencyEdges.count, 2)
                let request = ClusterWorkerGenerationRequest(targetNodeUUID: first.workerID, projectUUID: project, clusterOperationUUID: operation)
                let unassigned = try await firstSession.acceptedGeneration(
                    request, timeout: timeout, recorder: controlAudit, subject: subject
                )
                XCTAssertNil(unassigned)
                let offer = try XCTUnwrap(offers[first.workerID])
                let binding = try offer.confirmed(nodePlanSHA256: firstDigest)
                XCTAssertEqual(try ClusterWorkerAssignmentJournal(store: firstStore).accept(
                    binding, inputs: inputs, operationUUID: operation, authority: workerAuthority
                ), .accepted)
                let retained = try await firstSession.acceptedGeneration(
                    .init(targetNodeUUID: first.workerID, projectUUID: project, clusterOperationUUID: operation),
                    timeout: timeout, recorder: controlAudit, subject: subject
                )
                XCTAssertTrue(retained?.matches(binding, operationUUID: operation) == true)
                let digest = preview.commitment.clusterPlanSHA256
                let waiting = try await dispatch.execute(preview, confirmation: digest)
                XCTAssertEqual(state.withLock { $0.actions }, ["db", "api"])
                XCTAssertEqual(state.withLock { $0.received[apiID] }, .unavailable)
                XCTAssertEqual(waiting.first { $0.nodeUUID == first.workerID }?.result?.waitingPlacementID, webID)
                XCTAssertEqual(waiting.first { $0.nodeUUID == second.workerID }?.result?.status, .succeeded)

                let reopened = DaemonClusterWorkerLifecycleDispatch(repository: repository, links: links, auditRecorder: controlAudit)
                let authority = first.authority
                func restore(_ commitment: ClusterPlanCommitment) throws -> DaemonClusterWorkerLifecycleDispatch.Preview {
                    try reopened.restore(
                        offers: offers, operationUUID: operation, timeoutSeconds: 30, parallelism: 2,
                        commitment: commitment, expectedClusterSHA256: commitment.clusterPlanSHA256, clusterUUID: authority.clusterUUID,
                        membershipEpoch: authority.membershipEpoch, authoritySHA256: authority.authoritySHA256,
                        authorityGeneration: authority.authorityGeneration
                    )
                }
                XCTAssertThrowsError(try restore(ClusterPlanCommitment(nodePlans: preview.commitment.nodePlans))) {
                    XCTAssertEqual($0 as? ClusterPlanCommitmentError, .confirmationMismatch)
                }
                state.withLock {
                    $0.apiReady = true
                    $0.disconnectSourceOnReady = !retireAtDispatch
                    $0.disconnectBeforeDispatch = retireAtDispatch
                }
                let restored = try restore(preview.commitment)
                func resume() async throws -> [DaemonClusterWorkerLifecycleDispatch.Outcome] {
                    try await reopened.execute(
                        restored, confirmation: digest, completed: [second.workerID], waiting: [first.workerID: webID], subject: subject,
                        requireAuthorization: {
                            let retire = state.withLock { state in
                                guard state.disconnectBeforeDispatch, state.received[apiID] == .ready else { return false }
                                state.disconnectBeforeDispatch = false
                                return true
                            }
                            if retire { links.discardAbsent([first.workerID]) }
                        }
                    )
                }
                state.withLock { $0.reportSuccessor = true }
                let superseded = try await resume()
                XCTAssertEqual(superseded.first { $0.nodeUUID == first.workerID }?.result?.waitingPlacementID, webID)
                XCTAssertEqual(state.withLock { $0.received[apiID] }, .unavailable)
                state.withLock { $0.reportSuccessor = false }
                let disconnected = try await resume()
                XCTAssertEqual(disconnected.first { $0.nodeUUID == first.workerID }?.result?.waitingPlacementID, webID)
                XCTAssertEqual(state.withLock { $0.actions }, ["db", "api"])

                state.withLock {
                    $0.apiReady = false
                    $0.disconnectSourceOnReady = false
                }
                try await second.withSession(workerStore: secondStore, collectReadiness: { request, _ in
                    facts(request, placementID: apiID)
                }) { replacement, _ in
                    try register(second, replacement)
                    let unhealthy = try await resume()
                    XCTAssertEqual(unhealthy.first { $0.nodeUUID == first.workerID }?.result?.waitingPlacementID, webID)
                    XCTAssertEqual(state.withLock { $0.actions }, ["db", "api"])

                    state.withLock { $0.apiReady = true }
                    let finished = try await resume()
                    XCTAssertEqual(state.withLock { $0.actions }, ["db", "api", "web"])
                    XCTAssertEqual(finished.first { $0.nodeUUID == first.workerID }?.result?.status, .succeeded)
                    XCTAssertEqual(finished.first { $0.nodeUUID == second.workerID }?.result?.status, .alreadySucceeded)
                }
                func verifiedRecords(_ trail: TamperEvidentAuditTrail) throws -> [AuditRecord] {
                    let export = try trail.exportVerified()
                    XCTAssertEqual(try TamperEvidentAuditTrail.verifyExport(export).health, .healthy)
                    return try JSONDecoder().decode(AuditExportBundle.self, from: export).records.map(\.record)
                }
                let controlRecords = try verifiedRecords(controlAudit)
                let workerRecords = try verifiedRecords(workerAudit)
                for (outcome, count) in [("absent", 1), ("observed", 5)] {
                    let reasonCode = "cluster.assignment.generation.\(outcome)"
                    let recorded = controlRecords.filter { $0.reasonCode == reasonCode }
                    let accepted = workerRecords.filter { $0.reasonCode == reasonCode }
                    XCTAssertEqual(recorded.count, count)
                    XCTAssertEqual(recorded.map(\.requestID), accepted.map(\.requestID))
                    XCTAssertEqual(recorded.map(\.payloadDigest), accepted.map(\.payloadDigest))
                    XCTAssertEqual(recorded.map(\.operationRef), Array(repeating: operation.uuidString.lowercased(), count: count))
                    XCTAssertEqual(recorded.map(\.operationRef), accepted.map(\.operationRef))
                }
            }
        }
    }

    private struct ExchangeState {
        var actions: [String] = []
        var received: [UUID: ClusterDependencyState] = [:]
        var sequence: Int64 = 0
        var apiReady = false
        var disconnectSourceOnReady = false
        var disconnectBeforeDispatch = false
        var reportSuccessor = false
    }
}
