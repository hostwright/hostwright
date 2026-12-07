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
import HostwrightScheduler
import Synchronization
import XCTest

@testable import HostwrightDaemon
@testable import HostwrightState

final class DaemonClusterDrainAdmissionTests: XCTestCase {
    func testDrainPreviewRequiresFreshReadinessFromTheSurvivingWorker() async throws {
        try await exerciseDrain(progressive: false)
    }

    func testProgressiveDrainRecoversAcrossWorkerReceiptLoss() async throws {
        try await exerciseDrain(progressive: true)
    }

    private func exerciseDrain(progressive: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hostwright-drain-admission-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let control = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        let sourceStore = SQLiteStateStore(path: root.appendingPathComponent("source.sqlite").path)
        let survivorStore = SQLiteStateStore(path: root.appendingPathComponent("survivor.sqlite").path)
        let peerStore = SQLiteStateStore(path: root.appendingPathComponent("peer.sqlite").path)
        for store in [control, sourceStore, survivorStore, peerStore] { try store.migrate() }
        let enrolled = try MeasuredWorkerLink.makeWorkers(controlStore: control, count: 3)
        let workers = Array(enrolled.prefix(2))
        let source = workers[0]
        let survivor = workers[1]
        let peer = enrolled[2]
        let destinationMetadata = ClusterNodeRepository(store: control).metadata
        try destinationMetadata.apply(.label(key: "pool", value: "portable"), to: survivor.workerID)
        let project = UUID()
        let partialProject = UUID()
        let waveStops = Mutex<[UUID]>([])
        let waveStarts = Mutex<[UUID]>([])
        let peerVerifications = Mutex<[UUID]>([])
        let waveSourceBinding = Mutex<ClusterAssignmentBinding?>(nil)
        let staleWaveReadiness = Mutex(0)
        let waveSequence = Mutex<Int64>(0)
        let waveReadiness: @Sendable (ClusterWorkerReadinessCollection) -> [ClusterDependencyFact] = { request in
            request.targets.map { target in
                let sequence = waveSequence.withLock { value in
                    value += 1
                    return value
                }
                return .init(clusterOperationUUID: request.operationUUID, target: target, sequence: sequence, state: .ready,
                             observedAtMilliseconds: Int64(Date().timeIntervalSince1970 * 1_000), resourceUUID: target.placementID, restartVerified: nil)
            }
        }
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
        let controlAudit = TamperEvidentAuditTrail(store: control, keyStore: InMemoryAuditSigningKeyStore())
        let drain = DaemonClusterDrainAdmission(store: control, links: links, auditRecorder: controlAudit)
        let sourceAudit = TamperEvidentAuditTrail(store: sourceStore, keyStore: InMemoryAuditSigningKeyStore())
        let survivorAudit = TamperEvidentAuditTrail(store: survivorStore, keyStore: InMemoryAuditSigningKeyStore())
        let peerAudit = TamperEvidentAuditTrail(store: peerStore, keyStore: InMemoryAuditSigningKeyStore())
        let readiness = Mutex<(state: ClusterDependencyState, age: Int64)>((.started, 0))
        let observations = Mutex(0)
        let stopPlan = String(repeating: "e", count: 64)
        let stopOffers = Mutex<[ClusterWorkerPlanSliceRequest]>([])
        let stopExecutions = Mutex(0)
        let allowEffects = Mutex(false)
        enum DrainFixtureError: Error { case lostStopReceipt, lostPeerReceipt }
        let cordonDuringSourcePreview = Mutex(false)
        let destinationPlan = String(repeating: "d", count: 64)
        let destinationOffers = Mutex<[ClusterWorkerPlanSliceRequest]>([])
        let destinationExecutions = Mutex(0)
        let refuseDestinationPlan = Mutex(false)
        let changedDestinationPlan = Mutex(false)
        let changeCapacityDuringPreview = Mutex(false)
        let changeMetadataDuringPreview = Mutex(false)
        let survivorLeaf = Mutex<String?>(nil)
        let advanceDestinationReport: @Sendable (ResourceVector?) throws -> Void = { capacity in
            let previous = try XCTUnwrap(roster.load(nameOrUUID: survivor.workerID.uuidString)?.capacity)
            let next = try SchedulerNodeCapacitySnapshot(
                nodeID: survivor.workerID, capacity: capacity ?? previous.capacity.capacity,
                generation: previous.capacity.generation + 1, observedAt: previous.capacity.observedAt
            )
            let pressure = try SchedulerHostPressureRecord(
                nodeID: survivor.workerID, posture: previous.pressure.posture, generation: previous.pressure.generation + 1,
                observedAt: previous.pressure.observedAt, evidenceDigest: previous.pressure.evidenceDigest, policyState: previous.pressure.policyState
            )
            try roster.recordWorkerReport(.init(capacity: next, pressure: pressure, productVersion: previous.productVersion),
                authenticatedWorker: .init(clusterUUID: source.authority.clusterUUID, nodeUUID: survivor.workerID,
                    certificateGeneration: source.authority.authorityGeneration,
                    authoritySHA256: source.authority.authoritySHA256,
                    presentedLeaf: .server(try XCTUnwrap(survivorLeaf.withLock { $0 }))), authority: source.authority)
        }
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
            let measured = try await session.readCompatibleCapacity(timeout: timeout)
            let capacity = try SchedulerNodeCapacitySnapshot(
                nodeID: worker.workerID,
                capacity: ResourceVector(["cpu": 8, "memory": 4_294_967_296]),
                generation: measured.capacity.generation, observedAt: measured.capacity.observedAt
            )
            let received = try ClusterNodeCapacityReport(capacity: capacity, pressure: measured.pressure,
                                                         productVersion: measured.productVersion)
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

        try await source.withSession(workerStore: sourceStore, planSlice: { request, _ in
            if request.offer?.projectUUID == partialProject { return stopPlan }
            XCTAssertEqual(request.targetNodeUUID, source.workerID)
            XCTAssertEqual(request.command, .stop)
            XCTAssertEqual(request.supersededStop?.predecessor, assignments[source.workerID])
            XCTAssertEqual(request.supersededStop?.previousOperationUUID, operation)
            let offer = try XCTUnwrap(request.offer)
            XCTAssertEqual(offer.generation, 2)
            XCTAssertNotEqual(offer.fencingToken, assignments[source.workerID]?.fencingToken)
            let map = try JSONDecoder().decode(ClusterPlacementMap.self, from: Data(offer.inputs.canonicalPlacementMapJSON.utf8))
            XCTAssertEqual(map.replicas.map(\.nodeUUID), [survivor.workerID, survivor.workerID])
            XCTAssertEqual(map.replicas.map(\.epoch), [2, 1])
            stopOffers.withLock { $0.append(request) }
            if cordonDuringSourcePreview.withLock({ $0 }) {
                try roster.metadata.setCordoned(true, to: survivor.workerID)
            }
            return stopPlan
        }, executeSlice: { request, confirmation, _, requireLive in
            try requireLive()
            if request.offer?.projectUUID == partialProject {
                XCTAssertEqual(request.command, .stop)
                let binding = try XCTUnwrap(request.offer).confirmed(nodePlanSHA256: confirmation)
                waveSourceBinding.withLock { $0 = binding }
                let prior = waveStops.withLock { stops -> Int? in
                    guard !stops.contains(request.operationUUID) else { return nil }
                    stops.append(request.operationUUID)
                    return stops.count
                }
                if prior == 1 { throw DrainFixtureError.lostStopReceipt }
                return .init(status: prior == nil ? .alreadySucceeded : .succeeded,
                             operationUUID: request.operationUUID, nodePlanSHA256: confirmation)
            }
            guard allowEffects.withLock({ $0 }) else {
                XCTFail("A preview unexpectedly executed the source stop.")
                throw ClusterAssignmentStateError.invalidAuthority
            }
            XCTAssertEqual(request.command, .stop)
            XCTAssertEqual(confirmation, stopPlan)
            let attempt = stopExecutions.withLock { $0 += 1; return $0 }
            if attempt == 1 { throw DrainFixtureError.lostStopReceipt }
            return .init(status: .alreadySucceeded, operationUUID: request.operationUUID, nodePlanSHA256: confirmation)
        }, collectReadiness: { request, _ in
            guard request.binding.projectUUID == partialProject else { return [] }
            if let binding = waveSourceBinding.withLock({ $0 }), request.binding != binding {
                staleWaveReadiness.withLock { $0 += 1 }
                throw ClusterAssignmentStateError.staleAssignment
            }
            return waveReadiness(request)
        }, pressureProbe: DrainTestHostPressure(), workerExecutionAudit: sourceAudit) { sourceSession, sourceTimeout in
            let sourcePin = try await register(source, session: sourceSession, timeout: sourceTimeout)
            try await survivor.withSession(workerStore: survivorStore, planSlice: { request, _ in
                if request.offer?.projectUUID == partialProject { return destinationPlan }
                XCTAssertEqual(request.targetNodeUUID, survivor.workerID)
                XCTAssertEqual(request.command, .up)
                XCTAssertNil(request.supersededStop)
                XCTAssertEqual(request.assignmentGenerations, [survivor.workerID: 2])
                let offer = try XCTUnwrap(request.offer)
                XCTAssertEqual(offer.generation, 2)
                XCTAssertNotEqual(offer.fencingToken, assignments[survivor.workerID]?.fencingToken)
                let map = try JSONDecoder().decode(ClusterPlacementMap.self, from: Data(offer.inputs.canonicalPlacementMapJSON.utf8))
                XCTAssertEqual(map.replicas.map(\.nodeUUID), [survivor.workerID, survivor.workerID])
                XCTAssertEqual(map.replicas.map(\.epoch), [2, 1])
                XCTAssertEqual(map.nodeMetadata?.map(\.nodeUUID), [survivor.workerID])
                XCTAssertEqual(map.nodeMetadata?.first?.labels["pool"], "portable")
                destinationOffers.withLock { $0.append(request) }
                if refuseDestinationPlan.withLock({ $0 }) {
                    throw ClusterWorkerPlanRefusal(nodeUUID: survivor.workerID, reason: .imageUnavailable)
                }
                if changeCapacityDuringPreview.withLock({ $0 }) {
                    try advanceDestinationReport(nil)
                }
                if changeMetadataDuringPreview.withLock({ $0 }) {
                    try destinationMetadata.apply(.label(key: "pool", value: "changed"), to: survivor.workerID)
                }
                return changedDestinationPlan.withLock { $0 } ? String(repeating: "f", count: 64) : destinationPlan
            }, executeSlice: { request, confirmation, _, requireLive in
                try requireLive()
                if request.offer?.projectUUID == partialProject {
                    XCTAssertEqual(request.command, .up)
                    waveStarts.withLock { $0.append(request.operationUUID) }
                    return .init(status: .succeeded, operationUUID: request.operationUUID, nodePlanSHA256: confirmation)
                }
                guard allowEffects.withLock({ $0 }) else {
                    XCTFail("A preview unexpectedly executed a destination plan.")
                    throw ClusterAssignmentStateError.invalidAuthority
                }
                XCTAssertEqual(request.command, .up)
                XCTAssertEqual(confirmation, destinationPlan)
                XCTAssertEqual(try control.withValidatedConnection(readOnly: true) {
                    try $0.query("SELECT state FROM cluster_superseded_stops WHERE operation_uuid = ?",
                                 bindings: [.text(request.operationUUID.uuidString.lowercased())])
                }, [["completed"]])
                let charges = try journal.placementUsage(on: [source.workerID, survivor.workerID], excluding: UUID(),
                                                          authority: source.authority).filter { $0.projectUUID == project }
                XCTAssertFalse(charges.contains { $0.nodes.contains(source.workerID) })
                XCTAssertTrue(charges.contains { $0.nodes.contains(survivor.workerID) })
                destinationExecutions.withLock { $0 += 1 }
                return .init(status: .succeeded, operationUUID: request.operationUUID, nodePlanSHA256: confirmation)
            }, collectReadiness: { request, _ in
                if request.binding.projectUUID == partialProject { return waveReadiness(request) }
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
            }, pressureProbe: DrainTestHostPressure(), workerExecutionAudit: survivorAudit) { survivorSession, survivorTimeout in
                let survivorPin = try await register(survivor, session: survivorSession, timeout: survivorTimeout)
                survivorLeaf.withLock { $0 = survivorSession.worker.certificateSHA256 }
                func recordDeployment(
                    _ operation: UUID, project: UUID, inputs: ClusterAssignmentRecoveryInputs,
                    assignments: [UUID: ClusterAssignmentBinding], placementPins: [UUID: ClusterNodeRepository.PlacementPin]? = nil
                ) throws {
                    _ = try journal.begin(
                        operation: operation, project: project, planSHA256: plan, inputs: inputs,
                        options: .init(authority: source.authority, subject: owner, timeoutSeconds: 30, parallelism: 1),
                        assignments: assignments, placementPins: placementPins ?? [source.workerID: sourcePin, survivor.workerID: survivorPin],
                        authority: source.authority
                    )
                    for node in assignments.keys {
                        try journal.record(operation: operation, project: project, node: node,
                                           outcome: .init(status: .executed, result: "succeeded"), authority: source.authority)
                    }
                }
                let authorizer = DaemonClusterInitialUpAuthorization(store: control,
                    rbac: RBACAuthorizationEngine(repository: control.rbac), admission: AdmissionPolicyEngine(repository: control.admission))
                if progressive {
                    let partialManifest = try ManifestValidator.validated("""
                        version: 3
                        project: drain-partial
                        services:
                          web:
                            image: local/web:latest
                            replicas: 3
                            resources:
                              requests: {cpus: 1, memory: 256MiB}
                              limits: {cpus: 1, memory: 256MiB}
                            scheduling:
                              disruption: {minAvailable: 2}
                          bystander:
                            image: local/bystander:latest
                            resources:
                              requests: {cpus: 1, memory: 256MiB}
                              limits: {cpus: 1, memory: 256MiB}
                        """)
                    let partialPlacement = ClusterPlacementMap(projectUUID: partialProject, replicas: [
                        .init(serviceName: "web", replicaIndex: 0, nodeUUID: source.workerID, epoch: 1),
                        .init(serviceName: "web", replicaIndex: 1, nodeUUID: source.workerID, epoch: 1),
                        .init(serviceName: "web", replicaIndex: 2, nodeUUID: survivor.workerID, epoch: 1),
                        .init(serviceName: "bystander", replicaIndex: 0, nodeUUID: peer.workerID, epoch: 1),
                    ])
                    let partialInputs = try ClusterAssignmentRecoveryInputs(
                        canonicalManifest: ManifestCanonicalEncoder.encode(partialManifest),
                        canonicalPlacementMapJSON: String(decoding: ControlPlaneCanonicalJSON.encode(partialPlacement), as: UTF8.self)
                    )
                    let partialAssignments = try Dictionary(uniqueKeysWithValues: enrolled.map { worker in
                        let offer = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: partialProject, generation: 1,
                            fencingToken: UUID(), inputs: partialInputs)
                        return (worker.workerID, try offer.confirmed(nodePlanSHA256: plan))
                    })
                    let peerPlan = String(repeating: "f", count: 64)
                    try await peer.withSession(workerStore: peerStore, planSlice: { request, _ in
                        XCTAssertEqual(request.command, .stop)
                        XCTAssertEqual(request.supersededStop?.retainsLocalPlacements, true)
                        let offer = try XCTUnwrap(request.offer)
                        XCTAssertEqual(offer.projectUUID, partialProject)
                        let map = try JSONDecoder().decode(ClusterPlacementMap.self, from: Data(offer.inputs.canonicalPlacementMapJSON.utf8))
                        XCTAssertEqual(map.replicas.filter { $0.nodeUUID == peer.workerID },
                                       partialPlacement.replicas.filter { $0.nodeUUID == peer.workerID })
                        return peerPlan
                    }, executeSlice: { request, confirmation, _, requireLive in
                        try requireLive()
                        XCTAssertEqual(request.command, .stop)
                        XCTAssertEqual(request.supersededStop?.retainsLocalPlacements, true)
                        XCTAssertEqual(confirmation, peerPlan)
                        let attempt = peerVerifications.withLock { operations -> Int? in
                            guard !operations.contains(request.operationUUID) else { return nil }
                            operations.append(request.operationUUID)
                            return operations.count
                        }
                        if attempt == 1 { throw DrainFixtureError.lostPeerReceipt }
                        return .init(status: attempt == nil ? .alreadySucceeded : .succeeded,
                                     operationUUID: request.operationUUID, nodePlanSHA256: confirmation)
                    }, pressureProbe: DrainTestHostPressure(), workerExecutionAudit: peerAudit) { peerSession, peerTimeout in
                        _ = try await register(peer, session: peerSession, timeout: peerTimeout)
                        let partialPins = try Dictionary(uniqueKeysWithValues: enrolled.map { worker in
                            let node = try XCTUnwrap(roster.load(nameOrUUID: worker.workerID.uuidString))
                            return (worker.workerID, ClusterNodeRepository.PlacementPin(name: node.name,
                                metadataDigest: try XCTUnwrap(node.placementMetadataDigest()), report: try XCTUnwrap(node.capacity)))
                        })
                        try recordDeployment(UUID(), project: partialProject, inputs: partialInputs, assignments: partialAssignments, placementPins: partialPins)
                        try roster.metadata.setCordoned(true, to: source.workerID)
                        try roster.metadata.setCordoned(true, to: peer.workerID)
                        func charged(on node: UUID) throws -> Int {
                            let usage = try journal.placementUsage(on: [node], excluding: UUID(), authority: source.authority)
                            return try usage.filter { $0.projectUUID == partialProject }.map { item in
                                let map = try JSONDecoder().decode(ClusterPlacementMap.self, from: Data(item.inputs.canonicalPlacementMapJSON.utf8))
                                return map.replicas.count { $0.nodeUUID == node }
                            }.reduce(0, +)
                        }
                        for wave in 1...2 {
                            let partial = try await drain.preview(project: partialProject, node: source.workerID, output: .json, subject: owner)
                            let partialBody = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(partial.standardOutput.utf8)) as? [String: Any])
                            XCTAssertEqual(partial.exitCode, 0)
                            XCTAssertEqual((partialBody["held"] as? [[String: Any]])?.count, wave == 1 ? 1 : 0)
                            XCTAssertEqual((partialBody["destinations"] as? [[String: Any]])?.count, 1)
                            let digest = try XCTUnwrap(partialBody["drainPlanSHA256"] as? String)
                            let route = try CLIControlRoute.classify(arguments: ["node", "drain", source.workerID.uuidString, "--project",
                                partialProject.uuidString, "--confirm-plan", digest, "--json"])
                                .withAuthorizationScope(.init(projectIdentifier: partialProject.uuidString.lowercased(),
                                                              resourceIdentifier: source.workerID.uuidString.lowercased()))
                            let request = ControlRequestEnvelope(requestID: "drain-wave-\(wave)", operation: route.operation,
                                                                 timeoutMilliseconds: 15_000, body: route.requestBody())
                            let fence = try authorizer.drainFence(project: partialProject, node: source.workerID, digest: digest,
                                                                 caller: .init(request: request, actor: subject))
                            for attempt in 0..<(wave == 1 ? 4 : 2) {
                                let controller = DaemonClusterDrainAdmission(
                                    store: SQLiteStateStore(configuration: control.configuration), links: links, auditRecorder: controlAudit
                                )
                                let applied: CLIRunResult
                                do {
                                    applied = try await controller.confirm(project: partialProject, node: source.workerID, digest: digest,
                                                                           output: .json, operatorFence: fence)
                                } catch {
                                    XCTFail("Progressive drain wave \(wave), attempt \(attempt + 1) failed: \(error)")
                                    throw error
                                }
                                if wave == 1, attempt < 2 {
                                    XCTAssertNotEqual(applied.exitCode, 0)
                                    XCTAssertEqual(waveStarts.withLock { $0.count }, 0)
                                    XCTAssertEqual(try journal.load(project: partialProject)?.assignments, partialAssignments)
                                    XCTAssertEqual(try charged(on: source.workerID), 2 - attempt)
                                    XCTAssertEqual(try charged(on: peer.workerID), 1)
                                    continue
                                }
                                XCTAssertEqual(applied.exitCode, 0, applied.standardOutput)
                                let result = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(applied.standardOutput.utf8)) as? [String: Any])
                                XCTAssertEqual(result["remainingSourceReplicas"] as? Int, 2 - wave)
                            }
                            let active = try XCTUnwrap(journal.load(project: partialProject))
                            XCTAssertEqual(active.assignments[source.workerID]?.generation, wave == 1 ? 2 : nil)
                            XCTAssertEqual(active.assignments[survivor.workerID]?.generation, Int64(wave + 1))
                            XCTAssertEqual(active.assignments[peer.workerID]?.generation, Int64(wave + 1))
                            XCTAssertEqual(try charged(on: source.workerID), 2 - wave)
                            XCTAssertEqual(try charged(on: peer.workerID), 1)
                            XCTAssertEqual(waveStops.withLock { $0.count }, wave)
                            XCTAssertEqual(waveStarts.withLock { $0.count }, wave)
                            XCTAssertEqual(peerVerifications.withLock { $0.count }, wave)
                            let stopOperation = try XCTUnwrap(waveStops.withLock { $0.last })
                            let completions = try control.events.loadAll().filter { $0.type == ClusterEventKind.assignmentCompleted.rawValue }
                                .compactMap(ClusterEventPayload.decode)
                            let stops = completions.filter { $0.clusterOperationUUID == stopOperation && $0.nodeUUID == source.workerID }
                            XCTAssertEqual(stops.map(\.nodeUUID), [source.workerID])
                            let starts = completions.filter { $0.clusterOperationUUID == active.operationUUID && $0.nodeUUID != source.workerID }
                            XCTAssertEqual(starts.count, 2)
                            XCTAssertEqual(Set(starts.map(\.nodeUUID)), [survivor.workerID, peer.workerID])
                            XCTAssertTrue((stops + starts).allSatisfy { $0.assignmentLatencyMilliseconds != nil })
                        }
                        XCTAssertEqual(staleWaveReadiness.withLock { $0 }, 1)
                        func records(_ trail: TamperEvidentAuditTrail) throws -> [AuditRecord] {
                            let export = try trail.exportVerified()
                            XCTAssertEqual(try TamperEvidentAuditTrail.verifyExport(export).health, .healthy)
                            return try JSONDecoder().decode(AuditExportBundle.self, from: export).records.map(\.record)
                        }
                        let controlRecords = try records(controlAudit)
                        for (trail, command) in [(sourceAudit, "stop"), (peerAudit, "stop"), (survivorAudit, "up")] {
                            let workerRecords = try records(trail)
                            for scope in ["planning", "assignment"] {
                                let accepted = workerRecords.filter { $0.reasonCode == "cluster.\(scope).\(command).accepted" }
                                XCTAssertGreaterThanOrEqual(accepted.count, 2)
                                XCTAssertEqual(Set(accepted.compactMap(\.requestID)).count, accepted.count)
                                for record in accepted {
                                    let issued = try XCTUnwrap(controlRecords.first {
                                        $0.reasonCode == "cluster.\(scope).\(command).issued" && $0.requestID == record.requestID
                                    })
                                    XCTAssertEqual(issued.operationRef, record.operationRef)
                                    XCTAssertEqual(issued.payloadDigest, record.payloadDigest)
                                }
                            }
                        }
                    }
                    return
                }

                try recordDeployment(operation, project: project, inputs: inputs, assignments: assignments)
                let saved = try XCTUnwrap(journal.load(project: project))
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
                let volumeProject = UUID()
                var mountedManifest = manifest
                mountedManifest.volumes = ["data": .init(capacity: "512MiB")]
                mountedManifest.services[0].mounts = [.init(kind: .volume, source: "data", target: "/data")]
                mountedManifest.services[0].replicas = 1
                let ownedReplica = try XCTUnwrap(replicas.first { $0.nodeUUID == source.workerID })
                let volumePlacement = ClusterPlacementMap(projectUUID: volumeProject, replicas: [ownedReplica])
                let volumeInputs = try ClusterAssignmentRecoveryInputs(
                    canonicalManifest: ManifestCanonicalEncoder.encode(mountedManifest),
                    canonicalPlacementMapJSON: String(decoding: ControlPlaneCanonicalJSON.encode(volumePlacement), as: UTF8.self)
                )
                let volumeAssignment = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: volumeProject,
                    generation: 1, fencingToken: UUID(), inputs: volumeInputs).confirmed(nodePlanSHA256: plan)
                try recordDeployment(UUID(), project: volumeProject, inputs: volumeInputs,
                    assignments: [source.workerID: volumeAssignment], placementPins: [source.workerID: sourcePin])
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

                let mounted = try await drain.preview(project: volumeProject, node: source.workerID, output: .text)
                XCTAssertEqual(mounted.exitCode, 1)
                XCTAssertTrue(mounted.standardOutput.contains("Held web because it uses storage, credentials, or host access tied to its node"))
                XCTAssertEqual(observations.withLock { $0 }, 0)

                let held = try await drain.preview(project: project, node: source.workerID, output: .text)
                XCTAssertEqual(held.exitCode, 1)
                XCTAssertTrue(held.standardOutput.contains("0 surviving replicas are ready and 1 are required"))
                readiness.withLock { $0 = (.ready, 60_000) }
                let stale = try await drain.preview(project: project, node: source.workerID, output: .text)
                XCTAssertEqual(stale.exitCode, 1)
                readiness.withLock { $0 = (.ready, 0) }
                let admitted = try await drain.preview(project: project, node: source.workerID, output: .text)
                XCTAssertEqual(admitted.exitCode, 0, admitted.standardOutput)
                XCTAssertTrue(admitted.standardOutput.contains("Budget permits draining web[0]"))
                XCTAssertTrue(admitted.standardOutput.contains(survivor.workerID.uuidString.lowercased()))
                XCTAssertEqual(observations.withLock { $0 }, 3)
                XCTAssertTrue(admitted.standardOutput.contains(stopPlan))
                XCTAssertEqual(stopOffers.withLock { $0.count }, 1)
                XCTAssertEqual(try journal.load(project: project), saved)

                var environment = CLIEnvironment.live
                environment.clusterWorkerRemovals = authorityRepository
                environment.previewClusterDrain = { project, node, output, caller in
                    try await drain.preview(project: project, node: node, output: output, subject: caller?.actor.identifier)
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
                let moves = try XCTUnwrap(body["destinations"] as? [[String: Any]])
                XCTAssertEqual(moves.count, 1)
                let destination = try XCTUnwrap(moves.first?["destination"] as? [String: Any])
                XCTAssertEqual(destination["nodeUUID"] as? String, survivor.workerID.uuidString)
                XCTAssertEqual(destination["replicaIndex"] as? Int, 0)
                XCTAssertEqual(destination["epoch"] as? Int, 2)
                let digest = try XCTUnwrap(body["drainPlanSHA256"] as? String)
                XCTAssertNotNil(digest.wholeMatch(of: /[0-9a-f]{64}/))
                XCTAssertTrue(admitted.standardOutput.contains(digest))
                let sourcePlan = try XCTUnwrap(body["sourceStop"] as? [String: Any])
                XCTAssertEqual(sourcePlan["nodePlanSHA256"] as? String, stopPlan)
                XCTAssertEqual(sourcePlan["assignmentGeneration"] as? Int, 2)
                let acceptedOffers = stopOffers.withLock { $0 }
                XCTAssertEqual(acceptedOffers.count, 2)
                XCTAssertEqual(acceptedOffers.first?.operationUUID, acceptedOffers.last?.operationUUID)
                XCTAssertEqual(acceptedOffers.first?.offer, acceptedOffers.last?.offer)
                XCTAssertEqual(sourcePlan["operationUUID"] as? String, acceptedOffers.last?.operationUUID.uuidString)
                XCTAssertEqual(stopExecutions.withLock { $0 }, 0)
                let destinationPlans = try XCTUnwrap(body["destinationPlans"] as? [[String: Any]])
                XCTAssertEqual(destinationPlans.count, 1)
                XCTAssertEqual(destinationPlans.first?["nodePlanSHA256"] as? String, destinationPlan)
                XCTAssertEqual(destinationPlans.first?["nodeUUID"] as? String, survivor.workerID.uuidString)
                let acceptedDestinations = destinationOffers.withLock { $0 }
                XCTAssertEqual(acceptedDestinations.count, 2)
                XCTAssertEqual(acceptedDestinations.first?.operationUUID, acceptedDestinations.last?.operationUUID)
                XCTAssertEqual(acceptedDestinations.first?.offer, acceptedDestinations.last?.offer)
                XCTAssertNotEqual(acceptedDestinations.last?.operationUUID, acceptedOffers.last?.operationUUID)
                XCTAssertEqual(destinationExecutions.withLock { $0 }, 0)
                let forgedRoute = route.withAuthorizationScope(.init(projectIdentifier: project.uuidString.lowercased(),
                                                                    resourceIdentifier: survivor.workerID.uuidString.lowercased()))
                let forged = ControlRequestEnvelope(requestID: "forged-drain-scope", operation: route.operation, timeoutMilliseconds: 5_000, body: forgedRoute.requestBody())
                XCTAssertThrowsError(try CLIControlCommandExecutor.prepare(request: forged, environment: environment))

                changedDestinationPlan.withLock { $0 = true }
                let changed = try await drain.preview(project: project, node: source.workerID, output: .json)
                let changedBody = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(changed.standardOutput.utf8)) as? [String: Any])
                let changedDigest = try XCTUnwrap(changedBody["drainPlanSHA256"] as? String)
                XCTAssertNotEqual(changedDigest, digest)
                XCTAssertEqual((changedBody["sourceStop"] as? [String: Any])?["nodePlanSHA256"] as? String, stopPlan)
                changedDestinationPlan.withLock { $0 = false }

                try advanceDestinationReport(nil)
                let updated = try await drain.preview(project: project, node: source.workerID, output: .json)
                let updatedBody = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(updated.standardOutput.utf8)) as? [String: Any])
                XCTAssertEqual((updatedBody["destinationPlans"] as? [[String: Any]])?.first?["nodePlanSHA256"] as? String, destinationPlan)
                XCTAssertNotEqual(try XCTUnwrap(updatedBody["drainPlanSHA256"] as? String), digest)

                changeCapacityDuringPreview.withLock { $0 = true }
                do {
                    _ = try await drain.preview(project: project, node: source.workerID, output: .json)
                    XCTFail("A generation change during destination planning must invalidate the preview.")
                } catch let diagnostic as HostwrightDiagnostic {
                    XCTAssertEqual(diagnostic.code, .daemonConflict)
                    XCTAssertTrue(diagnostic.message.contains("Destination worker admission changed"))
                }
                changeCapacityDuringPreview.withLock { $0 = false }

                changeMetadataDuringPreview.withLock { $0 = true }
                do {
                    _ = try await drain.preview(project: project, node: source.workerID, output: .json)
                    XCTFail("A label change during destination planning must invalidate the preview.")
                } catch let diagnostic as HostwrightDiagnostic {
                    XCTAssertEqual(diagnostic.code, .daemonConflict)
                    XCTAssertTrue(diagnostic.message.contains("Destination worker admission changed"))
                }
                changeMetadataDuringPreview.withLock { $0 = false }
                try destinationMetadata.apply(.label(key: "pool", value: "portable"), to: survivor.workerID)

                refuseDestinationPlan.withLock { $0 = true }
                do {
                    _ = try await drain.preview(project: project, node: source.workerID, output: .json)
                    XCTFail("A worker refusal invalidates a capacity-admitted destination.")
                } catch let diagnostic as HostwrightDiagnostic {
                    XCTAssertEqual(diagnostic.code, .daemonConflict)
                    XCTAssertTrue(diagnostic.message.contains("The destination worker refused the drain plan"))
                }
                refuseDestinationPlan.withLock { $0 = false }
                XCTAssertEqual(destinationExecutions.withLock { $0 }, 0)
                XCTAssertEqual(stopExecutions.withLock { $0 }, 0)
                XCTAssertEqual(try journal.load(project: project), saved)

                cordonDuringSourcePreview.withLock { $0 = true }
                do {
                    let preview = try await drain.preview(project: project, node: source.workerID, output: .json)
                    XCTFail("Expected the concurrent cordon to invalidate the measured preview. \(preview.standardOutput)")
                } catch let diagnostic as HostwrightDiagnostic {
                    XCTAssertEqual(diagnostic.code, .daemonConflict)
                    XCTAssertTrue(diagnostic.message.contains("Destination worker admission changed"))
                }
                cordonDuringSourcePreview.withLock { $0 = false }
                try roster.metadata.setCordoned(false, to: survivor.workerID)
                XCTAssertEqual(stopExecutions.withLock { $0 }, 0)
                XCTAssertEqual(try journal.load(project: project), saved)

                try advanceDestinationReport(ResourceVector(["cpu": 2, "memory": 2_147_483_648]))
                let occupied = try journal.placementUsage(on: [survivor.workerID], excluding: project, authority: source.authority)
                XCTAssertEqual(occupied.map(\.projectUUID), [protectedProject])
                let full = try await drain.preview(project: project, node: source.workerID, output: .text)
                XCTAssertEqual(full.exitCode, 1)
                XCTAssertTrue(full.standardOutput.contains("no current enrolled worker can admit it"))
                XCTAssertEqual(try journal.load(project: project), saved)

                let previousStop = try XCTUnwrap(stopOffers.withLock { $0.last?.offer }).confirmed(nodePlanSHA256: stopPlan)
                try control.withValidatedConnection {
                    try $0.run("""
                        INSERT INTO cluster_superseded_stops (
                            operation_uuid, source_node_uuid, project_uuid, assignment_uuid, generation,
                            fencing_token, manifest_sha256, placement_map_sha256, reservation_json, stop_plan_sha256, state
                        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, '{}', ?, 'pending')
                        """, bindings: [
                            .text(operation.uuidString.lowercased()), .text(source.workerID.uuidString.lowercased()),
                            .text(project.uuidString.lowercased()), .text(UUID().uuidString.lowercased()),
                            .int64(1), .text(UUID().uuidString.lowercased()),
                            .text(previousStop.manifestSHA256), .text(previousStop.placementMapSHA256), .text(stopPlan)
                        ])
                }
                let observationsBeforeStop = observations.withLock { $0 }
                do {
                    _ = try await drain.preview(project: project, node: source.workerID, output: .text)
                    XCTFail("An unfinished fenced source stop must block a new drain.")
                } catch let diagnostic as HostwrightDiagnostic {
                    XCTAssertTrue(diagnostic.message.contains("unsettled disruption"))
                }
                XCTAssertEqual(observations.withLock { $0 }, observationsBeforeStop)
                XCTAssertEqual(stopExecutions.withLock { $0 }, 0)
                try control.withValidatedConnection {
                    try $0.run("UPDATE cluster_superseded_stops SET state = 'cancelled' WHERE operation_uuid = ?",
                               bindings: [.text(operation.uuidString.lowercased())])
                }
                XCTAssertFalse(try journal.hasUnsettledDisruptions(project: project))

                let observationsBeforePermit = observations.withLock { $0 }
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
                XCTAssertEqual(observations.withLock { $0 }, observationsBeforePermit)
                XCTAssertEqual(try journal.load(project: project), saved)

                try control.withValidatedConnection {
                    try $0.run("DELETE FROM cluster_disruption_permits WHERE cluster_operation_uuid = ?",
                               bindings: [.text(operation.uuidString.lowercased())])
                }
                try advanceDestinationReport(ResourceVector(["cpu": 8, "memory": 4_294_967_296]))
                let revised = try await drain.preview(project: project, node: source.workerID, output: .json)
                let approved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(revised.standardOutput.utf8)) as? [String: Any])
                let exact = try XCTUnwrap(approved["drainPlanSHA256"] as? String)
                let mutatingArguments = ["node", "drain", source.workerID.uuidString, "--project", project.uuidString,
                                         "--confirm-plan", exact, "--json"]
                let confirmRoute = try CLIControlRoute.classify(arguments: mutatingArguments)
                XCTAssertTrue(confirmRoute.mutating)
                let scoped = confirmRoute.withAuthorizationScope(.init(projectIdentifier: project.uuidString.lowercased(),
                                                                     resourceIdentifier: source.workerID.uuidString.lowercased()))
                let envelope = ControlRequestEnvelope(requestID: "drain-confirm", operation: scoped.operation,
                                                      timeoutMilliseconds: 15_000, body: scoped.requestBody())
                let caller = ClusterLifecycleCaller(request: envelope, actor: subject)
                let fence = try authorizer.drainFence(project: project, node: source.workerID, digest: exact, caller: caller)
                XCTAssertThrowsError(try authorizer.drainFence(project: project, node: survivor.workerID, digest: exact, caller: caller))
                XCTAssertThrowsError(try authorizer.drainFence(project: project, node: source.workerID, digest: digest, caller: caller))
                var confirmer = environment.authorizingClusterLifecycle(as: owner, caller: caller)
                confirmer.confirmClusterDrain = { project, node, digest, output, authenticated in
                    try await drain.confirm(project: project, node: node, digest: digest, output: output,
                        operatorFence: authorizer.drainFence(project: project, node: node, digest: digest, caller: authenticated))
                }
                let preparedConfirmation = try XCTUnwrap(CLIControlCommandExecutor.prepare(request: envelope, environment: confirmer))
                allowEffects.withLock { $0 = true }
                let first = try CLIControlResultContract.result(from: CLIControlCommandExecutor.execute(prepared: preparedConfirmation))
                XCTAssertNotEqual(first.exitCode, 0)
                XCTAssertEqual(stopExecutions.withLock { $0 }, 1)
                XCTAssertEqual(destinationExecutions.withLock { $0 }, 0)
                let interrupted = try XCTUnwrap(journal.loadDrain(project: project, confirmation: exact, authority: source.authority))
                XCTAssertFalse(interrupted.sourceStopped)
                XCTAssertEqual(try journal.load(project: project), saved)
                let rolloutPermits = ClusterDisruptionPermitRepository(store: control)
                XCTAssertThrowsError(try rolloutPermits.unsettled(operation: saved, authority: source.authority, now: Date())) {
                    XCTAssertEqual($0 as? ClusterDisruptionPermitError, .invalidScope)
                }
                let pendingCharges = try journal.placementUsage(on: [source.workerID, survivor.workerID], excluding: UUID(),
                                                                 authority: source.authority).filter { $0.projectUUID == project }
                XCTAssertTrue(pendingCharges.contains { $0.nodes.contains(source.workerID) })
                XCTAssertTrue(pendingCharges.contains { $0.nodes.contains(survivor.workerID) })
                XCTAssertThrowsError(try roster.metadata.setCordoned(false, to: source.workerID)) {
                    guard case ClusterNodeMetadataError.drainInProgress = $0 else {
                        return XCTFail("Expected an unfinished drain refusal.")
                    }
                }

                let reopened = SQLiteStateStore(configuration: control.configuration)
                let resumed = DaemonClusterDrainAdmission(store: reopened, links: links)
                try advanceDestinationReport(ResourceVector(["cpu": 2, "memory": 4_294_967_296]))
                do {
                    _ = try await resumed.confirm(project: project, node: source.workerID, digest: exact, output: .json, operatorFence: fence)
                    XCTFail("A lost receipt must not allow a stop retry against a smaller destination capacity.")
                } catch let diagnostic as HostwrightDiagnostic {
                    XCTAssertTrue(diagnostic.message.contains("no longer eligible"))
                }
                XCTAssertEqual(stopExecutions.withLock { $0 }, 1)
                XCTAssertEqual(destinationExecutions.withLock { $0 }, 0)
                try advanceDestinationReport(ResourceVector(["cpu": 8, "memory": 4_294_967_296]))
                let recovered = try await resumed.confirm(project: project, node: source.workerID, digest: exact, output: .json, operatorFence: fence)
                XCTAssertEqual(recovered.exitCode, 0, recovered.standardError + recovered.standardOutput)
                XCTAssertEqual(stopExecutions.withLock { $0 }, 2)
                XCTAssertEqual(destinationExecutions.withLock { $0 }, 1)
                let current = try XCTUnwrap(ClusterInitialUpJournal(store: reopened).load(project: project))
                XCTAssertEqual(current.operationUUID, interrupted.reservation.destinationOperation)
                XCTAssertEqual(current.assignments.keys.map { $0 }, [survivor.workerID])
                XCTAssertTrue(current.outcomes.values.allSatisfy { $0.status == .executed })
                let replay = try await resumed.confirm(project: project, node: source.workerID, digest: exact, output: .json, operatorFence: fence)
                XCTAssertEqual(replay.exitCode, 0)
                XCTAssertEqual(replay.standardOutput, recovered.standardOutput)
                XCTAssertEqual(stopExecutions.withLock { $0 }, 2)
                XCTAssertEqual(destinationExecutions.withLock { $0 }, 1)
                XCTAssertNoThrow(try roster.metadata.setCordoned(false, to: source.workerID))
            }
        }
    }
}


private struct DrainTestHostPressure: HostPressureProbe {
    func sample(at observationTime: Date) -> HostPressureSample { HostPressureSample(observedAt: observationTime) }
}
