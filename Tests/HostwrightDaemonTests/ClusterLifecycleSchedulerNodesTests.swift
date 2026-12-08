import Foundation
import HostwrightCLI
import HostwrightCommandTransport
import HostwrightControlPlane
import HostwrightCore
import HostwrightHealth
import HostwrightManifest
import HostwrightReconciler
import HostwrightRuntime
import HostwrightScheduler
import XCTest
@testable import HostwrightDaemon
@testable import HostwrightState

final class ClusterLifecycleSchedulerNodesTests: XCTestCase {
    func testOneOffRunPlacementChargesOneInstanceAndRejectsStaleConfirmation() throws {
        try withFixture { fixture in
            let now = fixture.now
            let pressure = SchedulerPressureAuthorityCoordinator(
                probe: NominalPressureProbe(), repository: fixture.store.schedulerAdmissions, clock: { now }
            )
            let control = try ClusterControlCapacitySampler(store: fixture.store).measure(
                nodeID: fixture.identity.nodeUUID, now: now, pressure: pressure
            )
            try ClusterNodeRepository(store: fixture.store).recordLocalControlReport(control, identity: fixture.identity, now: now)
            let cpus = control.capacity.capacity["cpu"]
            try fixture.record(fixture.report(cores: cpus + 2))
            let resources = HostwrightResourceSet(cpus: Int(cpus), memory: "256MiB")
            let manifest = HostwrightManifest(version: 3, project: "demo", services: [
                HostwrightService(name: "api", image: "example.invalid/demo:latest", replicas: 2,
                    resources: HostwrightResources(requests: resources, limits: resources)),
            ])
            let selector = DaemonClusterRunPlacement(store: fixture.store)
            let project = try XCTUnwrap(UUID(uuidString: fixture.project))
            let eligible = Set([fixture.identity.nodeUUID, fixture.worker])
            let selection = try selector.select(manifest: manifest, service: "api", subject: "owner",
                project: project, eligibleNodes: eligible, now: now)
            XCTAssertEqual(selection.nodeUUID, fixture.worker)
            XCTAssertEqual(selection.charge["cpu"], cpus + 1)
            XCTAssertNoThrow(try selector.requireCurrent(selection, manifest: manifest, service: "api", subject: "owner",
                project: project, eligibleNodes: eligible, now: now))
            XCTAssertThrowsError(try selector.requireCurrent(selection, manifest: manifest, service: "api", subject: "owner",
                project: project, eligibleNodes: [fixture.identity.nodeUUID], now: now))
            try fixture.record(fixture.report(generation: 2, cores: cpus + 2))
            XCTAssertThrowsError(try selector.requireCurrent(selection, manifest: manifest, service: "api", subject: "owner",
                project: project, eligibleNodes: eligible, now: now)) {
                XCTAssertEqual($0 as? SchedulerAdmissionError, .staleInput(field: "cluster-run-placement"))
            }
        }
    }

    func testOneOffRunRechecksCapacityWhenAClusterAssignmentIsConfirmed() throws {
        try withStore { store, _ in
            let fixture = try Fixture(store: store, enrolled: true, now: Date())
            let now = fixture.now
            let worker = fixture.worker
            let report = try fixture.report(cores: 3)
            try fixture.record(report)
            let selector = DaemonClusterRunPlacement(store: store)
            let resources = HostwrightResourceSet(cpus: 1, memory: "256MiB")
            func definition(_ name: String) -> HostwrightManifest {
                HostwrightManifest(version: 3, project: name, services: [
                    HostwrightService(name: "api", image: "example.invalid/demo:latest",
                        resources: HostwrightResources(requests: resources, limits: resources)),
                ])
            }
            let manifest = definition("one-off")
            let project = try XCTUnwrap(UUID(uuidString: fixture.project))
            let before = try selector.select(manifest: manifest, service: "api", subject: "owner",
                project: project, eligibleNodes: [worker], now: now)
            XCTAssertEqual(before.charge["cpu"], 2)
            let occupiedProject = UUID()
            let map = ClusterPlacementMap(projectUUID: occupiedProject, replicas: [
                .init(serviceName: "api", replicaIndex: 0, nodeUUID: worker, epoch: 1),
            ])
            let inputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: ManifestCanonicalEncoder.encode(definition("active")),
                canonicalPlacementMapJSON: String(decoding: ControlPlaneCanonicalJSON.encode(map), as: UTF8.self))
            let binding = try ClusterAssignmentBinding(assignmentUUID: UUID(), projectUUID: occupiedProject, generation: 1,
                fencingToken: UUID(), manifestSHA256: inputs.manifestSHA256, placementMapSHA256: inputs.placementMapSHA256,
                nodePlanSHA256: String(repeating: "f", count: 64))
            let node = try XCTUnwrap(ClusterNodeRepository(store: store).load(nameOrUUID: worker.uuidString, now: now))
            let pin = ClusterNodeRepository.PlacementPin(name: node.name, metadataDigest: try XCTUnwrap(node.placementMetadataDigest()), report: report)
            let journal = ClusterInitialUpJournal(store: store)
            _ = try journal.begin(operation: UUID(), project: occupiedProject, planSHA256: binding.nodePlanSHA256, inputs: inputs,
                options: .init(authority: fixture.authority, subject: "owner", timeoutSeconds: 20, parallelism: 1),
                assignments: [worker: binding], placementPins: [worker: pin], authority: fixture.authority)
            XCTAssertThrowsError(try selector.requireCurrent(before, manifest: manifest, service: "api", subject: "owner",
                project: project, eligibleNodes: [worker], now: now)) {
                XCTAssertEqual($0 as? SchedulerAdmissionError, .staleInput(field: "cluster-run-placement"))
            }
            XCTAssertThrowsError(try selector.select(manifest: manifest, service: "api", subject: "owner",
                project: project, eligibleNodes: [worker], now: now)) {
                XCTAssertEqual(($0 as? HostwrightDiagnostic)?.code, .daemonUnavailable)
            }
        }
    }

    func testPlacementExplanationUsesReportsWithoutWritingADecisionOrRefreshingCapacity() throws {
        try withFixture { fixture in
            let store = fixture.store
            let now = fixture.now
            let pressure = SchedulerPressureAuthorityCoordinator(
                probe: NominalPressureProbe(), repository: store.schedulerAdmissions, clock: { now }
            )
            let control = try ClusterControlCapacitySampler(store: store).measure(
                nodeID: fixture.identity.nodeUUID, now: now, pressure: pressure
            )
            try ClusterNodeRepository(store: store).recordLocalControlReport(control, identity: fixture.identity, now: now)
            let workerCPU = control.capacity.capacity["cpu"] + 1
            try fixture.record(fixture.report(cores: workerCPU))
            let resources = HostwrightResourceSet(cpus: Int(workerCPU), memory: "512MiB")
            let manifest = HostwrightManifest(version: 3, project: "demo", services: [
                HostwrightService(name: "web", image: "example.invalid/web:latest",
                                  resources: HostwrightResources(requests: resources, limits: resources))
            ])
            let advisor = ClusterPlacementAdvisor(store: fixture.store)
            let explanation = try advisor.explain(manifest: manifest, subjectID: "owner",
                                                  provider: .appleContainerCLI, runtime: "1.0.0", now: fixture.now)
            let decision = try XCTUnwrap(explanation.decision.workloadDecisions.first)
            XCTAssertEqual(decision.chosenNodeID, fixture.worker)
            XCTAssertNotNil(decision.scoreComponents)
            XCTAssertTrue(decision.filterFailures.contains { $0.nodeID == fixture.identity.nodeUUID })
            XCTAssertNil(try fixture.store.schedulerAdmissions.decision(id: explanation.decision.decisionID))

            let text = """
                version: 3
                project: demo
                services:
                  web:
                    image: example.invalid/web:latest
                    replicas: 9
                    resources:
                      requests: {cpus: 1, memory: 512MiB}
                      limits: {cpus: 1, memory: 512MiB}
                """
            var environment = CLIEnvironment.live
            environment.fileExists = { _ in false }
            environment.readBoundedTextFile = { _, _ in text }
            environment.lifecycleScheduler = LocalLifecycleScheduler.context(
                subjectID: "owner", store: store, configPath: "/unused", pressure: pressure
            )
            environment.explainClusterPlacement = { manifest, subjectID in
                try ClusterPlacementAdvisor(store: store).explain(manifest: manifest, subjectID: subjectID,
                                                                 provider: .appleContainerCLI, runtime: "1.0.0", now: now)
            }
            let arguments = ["explain", "placement", "web", "--config", "/test/hostwright.yaml", "--json"]
            func explain(_ flags: [String]) throws -> CLIRunResult {
                let route = try CLIControlRoute.classify(arguments: arguments + flags).withAuthorizationScope(
                    CLIControlAuthorizationScope(projectIdentifier: HostwrightResourceUUID.legacy(
                        kind: "project", identifier: "project-demo"
                    ), resourceIdentifier: nil)
                )
                let response = try XCTUnwrap(CLIControlCommandExecutor.execute(
                    request: ControlRequestEnvelope(requestID: "explain", operation: route.operation, body: route.requestBody()),
                    environment: environment
                ))
                return try CLIControlResultContract.result(from: response)
            }
            let result = try explain([])
            XCTAssertEqual(result.exitCode, 0, result.standardError)
            let page = try JSONDecoder().decode(ExplanationPage.self, from: Data(result.standardOutput.utf8))
            let row = try XCTUnwrap(page.replicas.first)
            XCTAssertEqual(row.index, 0)
            XCTAssertEqual(Set([try XCTUnwrap(row.decision.chosenNodeID)]
                               + row.decision.feasibleAlternatives.map(\.nodeID)), [fixture.worker, fixture.identity.nodeUUID])
            XCTAssertEqual(page.replicas.map(\.index), Array(0..<8))
            let nextReplica = try XCTUnwrap(page.nextReplica)
            let continuation = ["--from-replica", String(nextReplica), "--input-digest", page.inputDigest]
            let second = try explain(continuation)
            XCTAssertEqual(second.exitCode, 0, second.standardError)
            let remaining = try JSONDecoder().decode(ExplanationPage.self, from: Data(second.standardOutput.utf8))
            XCTAssertEqual(remaining.replicas.map(\.index), [8])
            XCTAssertEqual(remaining.decisionID, page.decisionID)
            XCTAssertNil(remaining.nextReplica)

            let metadata = ClusterNodeRepository(store: store).metadata
            try metadata.apply(.label(key: "zone", value: "west"), to: fixture.worker)
            let changedMetadata = try explain(continuation)
            XCTAssertNotEqual(changedMetadata.exitCode, 0)
            XCTAssertTrue(changedMetadata.standardError.contains("Placement inputs changed."), changedMetadata.standardError)
            try metadata.apply(.label(key: "zone", value: nil), to: fixture.worker)
            XCTAssertEqual(try explain(continuation).exitCode, 0)

            try fixture.record(fixture.report(generation: 2, cores: workerCPU))
            let changed = try explain(continuation)
            XCTAssertNotEqual(changed.exitCode, 0)
            XCTAssertTrue(changed.standardError.contains("Placement inputs changed."), changed.standardError)

            let later = fixture.now.addingTimeInterval(31)
            let stale = try advisor.explain(manifest: manifest, subjectID: "owner",
                                            provider: .appleContainerCLI, runtime: "1.0.0", now: later)
            XCTAssertEqual(stale.exclusions[fixture.worker], "capacity-stale")
            XCTAssertNil(stale.decision.workloadDecisions.first?.chosenNodeID)
            XCTAssertEqual(
                try fixture.store.schedulerAdmissions.hostPressure(nodeID: fixture.identity.nodeUUID), control.pressure
            )
        }
    }

    private struct ExplanationPage: Decodable {
        struct Replica: Decodable {
            let index: Int
            let decision: SchedulerWorkloadDecision
        }
        let replicas: [Replica]
        let inputDigest: String
        let decisionID: UUID
        let nextReplica: Int?
    }

    func testCordonFencesPlacementAndUncordonRestoresEligibility() throws {
        try withStore { store, _ in
            let fixture = try Fixture(store: store, enrolled: true, now: Date())
            let report = try fixture.report()
            try fixture.record(report)
            let roster = ClusterNodeRepository(store: fixture.store)
            let node = try XCTUnwrap(roster.load(nameOrUUID: "worker", now: fixture.now))
            let pin = ClusterNodeRepository.PlacementPin(
                name: node.name, metadataDigest: try XCTUnwrap(node.placementMetadataDigest()), report: report
            )
            var environment = CLIEnvironment.live
            environment.clusterNodeRoster = roster
            func prepare(_ action: String, identifier: String = "worker", declaredID: String? = nil) throws -> CLIControlPreparedCommand {
                let route = try CLIControlRoute.classify(arguments: ["node", action, identifier, "--json"])
                    .withAuthorizationScope(.init(projectIdentifier: nil, resourceIdentifier: declaredID))
                XCTAssertTrue(route.mutating)
                let prepared = try CLIControlCommandExecutor.prepare(
                    request: ControlRequestEnvelope(requestID: UUID().uuidString, operation: route.operation, body: route.requestBody()),
                    environment: environment
                )
                return try XCTUnwrap(prepared)
            }
            func checkPin() throws {
                try fixture.store.withValidatedConnection(readOnly: true) {
                    try ClusterNodeRepository.requirePlacementPins([fixture.worker: pin], on: $0)
                }
            }
            let unbound = HostwrightCLI.run(arguments: ["node", "cordon", "worker"], environment: environment)
            XCTAssertNotEqual(unbound.exitCode, 0)
            XCTAssertThrowsError(try prepare("cordon", declaredID: UUID().uuidString.lowercased()))

            let cordon = try prepare("cordon")
            XCTAssertEqual(cordon.route.authorizationScope.resourceIdentifier, fixture.worker.uuidString.lowercased())
            try checkPin()
            for _ in 0..<2 {
                let result = try CLIControlResultContract.result(from: CLIControlCommandExecutor.execute(prepared: cordon))
                XCTAssertEqual(result.exitCode, 0, result.standardError)
                let response = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.standardOutput.utf8)) as? [String: Any])
                XCTAssertEqual(response["cordoned"] as? Bool, true)
            }
            XCTAssertEqual(try fixture.snapshot().exclusions[fixture.worker], "cordoned")
            XCTAssertThrowsError(try checkPin()) {
                XCTAssertEqual($0 as? SchedulerAdmissionError, .staleInput(field: "cluster-placement"))
            }

            let uncordon = try prepare("uncordon", identifier: fixture.worker.uuidString.lowercased())
            XCTAssertEqual(try CLIControlResultContract.result(from: CLIControlCommandExecutor.execute(prepared: uncordon)).exitCode, 0)
            XCTAssertTrue(try fixture.snapshot().input.nodes.contains { $0.nodeID == fixture.worker })
            try checkPin()
            let events = try fixture.store.events.loadAll().map(\.type).filter {
                $0 == "cluster.node.cordoned" || $0 == "cluster.node.uncordoned"
            }
            XCTAssertEqual(events.sorted(), ["cluster.node.cordoned", "cluster.node.uncordoned"])

            _ = try ClusterWorkerRemovalRepository(store: fixture.store).revokeWorker(
                fixture.worker, authority: fixture.authority, operationUUID: UUID(), now: fixture.now
            )
            XCTAssertThrowsError(try roster.metadata.setCordoned(true, to: fixture.worker)) {
                XCTAssertEqual($0 as? ClusterNodeMetadataError, .targetUnavailable)
            }
            XCTAssertEqual(try fixture.snapshot().exclusions[fixture.worker], "revoked")
        }
    }

    func testPlacementUsesTheRosterUUIDAndEachNodesOwnCapacityAndPressure() throws {
        try withFixture { fixture in
            let controlCapacity = try ClusterControlCapacitySampler(store: fixture.store)
                .measure(nodeID: fixture.identity.nodeUUID, now: fixture.now).capacity.capacity
            let cores = controlCapacity["cpu"] + 1
            let worker = try fixture.report(cores: cores)
            try fixture.record(worker)
            let snapshot = try fixture.snapshot(cpu: cores)
            XCTAssertEqual(Set(snapshot.input.nodes.map(\.nodeID)), [fixture.identity.nodeUUID, fixture.worker])
            XCTAssertEqual(snapshot.reports[fixture.worker], worker)
            for node in snapshot.input.nodes {
                let report = try XCTUnwrap(snapshot.reports[node.nodeID])
                XCTAssertEqual(node.capacity, report.capacity.capacity)
                XCTAssertEqual(node.posture, report.pressure.posture)
                XCTAssertEqual(node.topologyDomains["hostwright.io/node"], node.snapshot.labels["hostwright.io/node"])
            }
            XCTAssertEqual(
                try SchedulerEngine().plan(snapshot.input).workloadDecisions.first?.chosenNodeID, fixture.worker
            )
        }
    }

    func testManifestPreferencesRebalanceTheSecondReplicaAcrossMeasuredNodes() throws {
        try withFixture { fixture in
            try fixture.record(fixture.report())
            let roster = ClusterNodeRepository(store: fixture.store)
            try roster.metadata.apply(.label(key: "zone", value: "east"), to: fixture.identity.nodeUUID)
            try roster.metadata.apply(.label(key: "zone", value: "west"), to: fixture.worker)
            try roster.metadata.apply(.label(key: "tier", value: "preferred"), to: fixture.worker)
            let manifest = try ManifestValidator.validated("""
                version: 3
                project: demo
                services:
                  web:
                    image: ghcr.io/example/web:latest
                    replicas: 2
                    resources:
                      requests:
                        cpus: 1
                        memory: 512MiB
                      limits:
                        cpus: 1
                        memory: 512MiB
                    scheduling:
                      preferredAffinity:
                        - weight: 10
                          key: tier
                          operator: in
                          values: [preferred]
                      topologySpread:
                        - topologyKey: zone
                          maxSkew: 1
                          whenUnsatisfiable: schedule-anyway
                """)
            let admissions = try ManifestSchedulerAdmissionBridge.admit(manifest: manifest, subjectID: "owner")
            let input = try SchedulerEngineInput(
                pendingWorkloads: admissions.map(\.workload), nodes: fixture.input(cpu: 1).nodes,
                scoringWeights: SchedulerScoreWeights(
                    fragmentation: 0, fairness: 0, topology: 1, locality: 0,
                    hostPressureEnergy: 0, disruption: 0
                )
            )
            XCTAssertTrue(LocalLifecycleScheduler.supports(input))
            let snapshot = try fixture.snapshot(input: input, at: fixture.now)
            let plan = try SchedulerEngine().plan(snapshot.input)
            let decisions = plan.workloadDecisions
            XCTAssertEqual(decisions.map(\.chosenNodeID), [fixture.worker, fixture.identity.nodeUUID])
            let first = try XCTUnwrap(decisions.first)
            XCTAssertTrue(first.explanation.detailKeys.contains("score:preferred-affinity:reward=2500"))
            let second = try XCTUnwrap(decisions.dropFirst().first)
            XCTAssertTrue(second.explanation.detailKeys.contains {
                $0.hasPrefix("score:schedule-anyway:zone:") && $0.contains("projected-skew=0")
            })
            let worker = try XCTUnwrap(second.feasibleAlternatives.first { $0.nodeID == fixture.worker })
            XCTAssertTrue(worker.topologyDetails?.contains {
                $0.hasPrefix("score:schedule-anyway:zone:") && $0.contains("projected-skew=2")
            } == true)
            XCTAssertTrue(try roster.list(after: nil, now: fixture.now).nodes.allSatisfy { $0.labels == nil && $0.taints == nil })

            try roster.metadata.apply(.setTaint(try NodeTaint(key: "dedicated", effect: .noSchedule)), to: fixture.worker)
            let tainted = try fixture.snapshot(input: input, at: fixture.now)
            let revised = try SchedulerEngine().plan(tainted.input)
            XCTAssertNotEqual(revised.inputDigest, plan.inputDigest)
            XCTAssertEqual(revised.workloadDecisions.first?.chosenNodeID, fixture.identity.nodeUUID)
            XCTAssertTrue(revised.workloadDecisions.first?.filterFailures.contains {
                $0.nodeID == fixture.worker && $0.code == .untoleratedTaint
            } == true)
        }
    }

    func testWorkerAffinityCannotOverrideControlHostFeaturesAndImageTrustStaysPortable() throws {
        try withFixture { fixture in
            try fixture.record(fixture.report())
            let preferredWorker = """
                version: 3
                project: demo
                services:
                  web:
                    image: ghcr.io/example/web@sha256:\(String(repeating: "a", count: 64))
                    resources:
                      requests: {cpus: 1, memory: 256MiB}
                      limits: {cpus: 1, memory: 256MiB}
                    scheduling:
                      preferredAffinity:
                        - {key: hostwright.io/node, operator: in, values: [worker], weight: 100}
                """
            func plan(_ text: String) throws -> SchedulerWorkloadDecision {
                let manifest = try ManifestValidator.validated(text)
                let admissions = try ManifestSchedulerAdmissionBridge.map(
                    manifest: manifest, subjectID: "owner", controlHostNodeID: fixture.identity.nodeUUID
                )
                try admissions.forEach { try $0.requireRuntimeAdmission() }
                let input = try SchedulerEngineInput(
                    pendingWorkloads: admissions.map(\.workload), nodes: fixture.input(cpu: 1).nodes,
                    scoringWeights: SchedulerScoreWeights(
                        fragmentation: 0, fairness: 0, topology: 1, locality: 0, hostPressureEnergy: 0, disruption: 0
                    )
                )
                let snapshot = try fixture.snapshot(input: input, at: fixture.now)
                return try XCTUnwrap(SchedulerEngine().plan(snapshot.input).workloadDecisions.first)
            }
            XCTAssertEqual(try plan(preferredWorker).chosenNodeID, fixture.worker)
            let hostAccess = """
                    networks: [guarded]
                    hostAccess:
                      - {hostname: local.hostwright.internal, protocol: tcp, addressClass: loopback, port: 8080}
                networks:
                  guarded: {}
                """
            let hostBoundFeatures: [(SchedulerControlHostFeature, String)] = [
                (.bindMount, "    volumes: [{type: bind, source: ./data, target: /data, readOnly: true}]"),
                (.hostAccess, hostAccess),
                (.fileSecret, "    secretEnv: {TOKEN: 'local-file:///var/db/hostwright/secret'}"),
                (.fileSecret, "    secretEnv: {TOKEN: 'env-file:///var/db/hostwright/project.env#VALUE'}"),
            ]
            for (feature, manifestAddition) in hostBoundFeatures {
                let pinned = try plan(preferredWorker + "\n" + manifestAddition)
                XCTAssertEqual(pinned.chosenNodeID, fixture.identity.nodeUUID, feature.rawValue)
                XCTAssertFalse(pinned.feasibleAlternatives.contains { $0.nodeID == fixture.worker }, feature.rawValue)
                XCTAssertTrue(pinned.filterFailures.contains {
                    $0.nodeID == fixture.worker && $0.message == feature.description
                }, feature.rawValue)
            }
            let imageTrust = """
                imagePolicy: require-digest
                imageTrust:
                  threshold: 1
                  authorities:
                    - id: signer
                      type: keyed
                      publicKey: /var/db/hostwright/release.pub
                """
            XCTAssertEqual(try plan(preferredWorker + "\n" + imageTrust).chosenNodeID, fixture.worker)
        }
    }

    func testStaleAndUnavailableReportsAreExplainedAndNeverBecomeCandidates() throws {
        try withFixture { fixture in
            let missing = try fixture.snapshot()
            XCTAssertEqual(missing.exclusions[fixture.worker], "capacity-unavailable")
            XCTAssertNil(missing.input.nodes.first { $0.nodeID == fixture.worker })
            try fixture.record(fixture.report())
            let stale = try fixture.snapshot(offset: 31)
            XCTAssertEqual(stale.exclusions[fixture.worker], "capacity-stale")
            XCTAssertNil(stale.input.nodes.first { $0.nodeID == fixture.worker })
            let data = try stale.encodeDecision(SchedulerEngine().plan(stale.input))
            let result = try JSONDecoder().decode(ControlPlaneJSONValue.self, from: data)
            guard case .object(let fields) = result else { return XCTFail("Expected decision object") }
            XCTAssertEqual(fields["excludedNodes"], .object([fixture.worker.uuidString.lowercased(): .string("capacity-stale")]))
        }
    }

    func testMismatchedWorkerReleaseIsVisibleAndExcludedFromPlacement() throws {
        try withFixture { fixture in
            let report = try fixture.report(productVersion: "0.0.1")
            try fixture.record(report)
            let roster = ClusterNodeRepository(store: fixture.store)
            let worker = try XCTUnwrap(roster.load(nameOrUUID: fixture.worker.uuidString, now: fixture.now))
            XCTAssertEqual(worker.condition, "VersionSkew")
            XCTAssertEqual(worker.capacity?.productVersion, "0.0.1")
            XCTAssertEqual(worker.capacityStatus, .current)
            let snapshot = try fixture.snapshot(cpu: 1)
            XCTAssertEqual(snapshot.input.nodes.map(\.nodeID), [fixture.identity.nodeUUID])
            XCTAssertEqual(snapshot.exclusions[fixture.worker], "version-skew")
        }
    }

    func testLivePlacementRequiresTheRosterIdentityForControlHostPins() throws {
        try withFixture { fixture in
            try fixture.record(fixture.report())
            XCTAssertThrowsError(try fixture.snapshot(controlHostNodeID: fixture.worker)) {
                XCTAssertEqual($0 as? SchedulerAdmissionError, .staleInput(field: "cluster-control-identity"))
            }

            let valid = try fixture.snapshot(controlHostNodeID: fixture.identity.nodeUUID)
            let decision = try XCTUnwrap(SchedulerEngine().plan(valid.input).workloadDecisions.first)
            XCTAssertEqual(decision.chosenNodeID, fixture.identity.nodeUUID)
        }
    }

    func testWorkerRevokedAfterItsReportIsExcluded() throws {
        try withFixture { fixture in
            try fixture.record(fixture.report())
            XCTAssertNotNil(try fixture.snapshot().reports[fixture.worker])
            _ = try ClusterWorkerRemovalRepository(store: fixture.store).revokeWorker(
                fixture.worker, authority: fixture.authority, operationUUID: UUID(), now: fixture.now
            )
            let revoked = try fixture.snapshot()
            XCTAssertNil(revoked.reports[fixture.worker])
            XCTAssertEqual(revoked.exclusions[fixture.worker], "revoked")
        }
    }

    func testChangedCapacityGenerationRefusesApplyBeforeRuntimeAuthority() throws {
        try withStore { store, root in
            let fixture = try Fixture(store: store, enrolled: true, now: Date())
            let config = root.appendingPathComponent("hostwright.yaml")
            try Data("cluster".utf8).write(to: config)
            let provider = RuntimeProviderID.appleContainerCLI
            let timestamp = ISO8601DateFormatter().string(from: fixture.now)
            try store.desiredStates.registerProjectForAdmission(StateProjectRecord(
                id: "project-demo", name: "demo", manifestPath: config.path,
                manifestHash: String(repeating: "e", count: 64), createdAt: timestamp, updatedAt: timestamp,
                resourceUUID: fixture.project, manifestVersion: HostwrightContractVersions.manifest,
                mutationProvider: provider.rawValue, providerGeneration: 1
            ))
            let repository = store.schedulerAdmissions
            let coordinator = SchedulerPressureAuthorityCoordinator(
                probe: SchedulerMacOSHostPressureProbe(), repository: repository, clock: { Date() }
            )
            let metadata = RuntimeAdapterMetadata(
                providerID: provider, adapterName: "apple-container-cli", adapterVersion: "1",
                runtimeName: "apple-container-cli", supportsMutation: true, capabilities: [.readOnlyObservation]
            )
            let authority = HostwrightDaemonControlService.makeSchedulerAuthorityProvider(
                store: store, repository: repository, configPath: config.path,
                pressureCoordinator: coordinator, runtimeMetadata: metadata, runtimeVersion: { "1.0.0" }
            )
            let refresh = HostwrightDaemonControlService.makeSchedulerPressureRefresher(
                store: store, pressureCoordinator: coordinator, runtimeMetadata: metadata, runtimeVersion: { "1.0.0" }
            )
            let measured = try ClusterControlCapacitySampler(store: store)
                .measure(nodeID: fixture.identity.nodeUUID, now: fixture.now)
            let cores = measured.capacity.capacity["cpu"] + 1
            try fixture.record(fixture.report(cores: cores))
            let input = try fixture.input(cpu: cores)
            let inputValue = try JSONDecoder().decode(
                ControlPlaneJSONValue.self, from: ControlPlaneCanonicalJSON.encode(input)
            )
            let plan = try XCTUnwrap(SchedulerControlOperations.handle(
                request: ControlRequestEnvelope(
                    protocolRevision: .current, requestID: "cluster-plan", operation: "scheduler.plan",
                    timeoutMilliseconds: 1_000, body: .object([
                        "projectID": .string(fixture.project), "input": inputValue
                    ])
                ), repository: repository, now: { timestamp }, authorityProvider: authority, pressureRefresher: refresh
            ))
            XCTAssertEqual(plan.status, .completed, String(describing: plan.error))
            let decision = try JSONDecoder().decode(SchedulerDecision.self, from: ControlPlaneCanonicalJSON.encode(
                try XCTUnwrap(plan.result)
            ))
            XCTAssertEqual(decision.workloadDecisions.first?.chosenNodeID, fixture.worker)
            let workload = try XCTUnwrap(input.pendingWorkloads.first)
            let artifact = try XCTUnwrap(repository.decisionArtifact(id: decision.decisionID))
            let binding = try XCTUnwrap(artifact.binding(for: workload.workloadID))
            XCTAssertEqual(binding.capacityGeneration, 1)
            XCTAssertNil(binding.runtimeOwnership)
            XCTAssertNotNil(binding.nodeMetadataDigest)

            let request = ControlRequestEnvelope(
                protocolRevision: .current, requestID: "cluster-apply", operation: "scheduler.apply",
                timeoutMilliseconds: 1_000, body: .object([
                    "projectID": .string(fixture.project), "decisionID": .string(decision.decisionID.uuidString),
                    "workloadID": .string(workload.workloadID.uuidString), "expectedInputDigest": .string(decision.inputDigest)
                ])
            )
            func apply() throws -> ControlResponseEnvelope {
                try XCTUnwrap(SchedulerControlOperations.handle(
                    request: request, repository: repository, subjectID: "owner", now: { timestamp },
                    authorityProvider: authority, runtimeMutation: { _, _ in
                        XCTFail("A worker placement must never reach the local runtime.")
                        return .null
                    }
                ))
            }
            XCTAssertEqual(try apply().error?.code, "schedulerRemotePlacementRequiresAssignment")

            let roster = ClusterNodeRepository(store: store)
            let nodeMetadata = roster.metadata
            let pressure = try fixture.report(cores: cores).pressure
            let issued = try SchedulerAdmissionCurrentAuthority(
                nodeCapacityDigest: binding.capacityDigest, nodeCapacityGeneration: binding.capacityGeneration,
                configDigest: artifact.configDigest, profileDigest: artifact.profileDigest,
                lifecyclePlanDigest: artifact.lifecyclePlanDigest, expectedNodeEpoch: 1,
                expectedPressureGeneration: pressure.generation, expectedPressureEvidenceDigest: pressure.evidenceDigest,
                expectedPressurePosture: pressure.posture.pressure, leaseCreatedAt: timestamp,
                leaseExpiresAt: ISO8601DateFormatter().string(from: fixture.now.addingTimeInterval(60))
            )
            try nodeMetadata.setCordoned(true, to: fixture.worker)
            XCTAssertThrowsError(try repository.applyDecision(
                decisionID: decision.decisionID, projectUUID: fixture.project, workloadID: workload.workloadID,
                expectedInputDigest: artifact.inputDigest, currentAuthority: issued
            )) {
                XCTAssertEqual(($0 as? SchedulerAdmissionError)?.stableKey, "stale-input:node-placement-metadata")
            }
            XCTAssertEqual(try apply().error?.code, "schedulerApplyRejected")
            try nodeMetadata.setCordoned(false, to: fixture.worker)

            try nodeMetadata.apply(.setTaint(try NodeTaint(key: "dedicated", effect: .noSchedule)), to: fixture.worker)
            let tainted = try authority(fixture.project, decision, nil)
            XCTAssertThrowsError(try tainted.currentAuthority(for: binding)) {
                XCTAssertEqual(($0 as? SchedulerAdmissionError)?.stableKey, "stale-input:node-placement-metadata")
            }
            XCTAssertThrowsError(try repository.applyDecision(
                decisionID: decision.decisionID, projectUUID: fixture.project, workloadID: workload.workloadID,
                expectedInputDigest: artifact.inputDigest, currentAuthority: issued
            )) {
                XCTAssertEqual(($0 as? SchedulerAdmissionError)?.stableKey, "stale-input:node-placement-metadata")
            }
            XCTAssertEqual(try apply().error?.code, "schedulerApplyRejected")
            try nodeMetadata.apply(.removeTaint(key: "dedicated", effect: .noSchedule), to: fixture.worker)
            XCTAssertEqual(try apply().error?.code, "schedulerRemotePlacementRequiresAssignment")

            try fixture.record(fixture.report(generation: 2, cores: cores + 1))
            let current = try authority(fixture.project, decision, nil)
            XCTAssertThrowsError(try current.currentAuthority(for: binding)) {
                XCTAssertEqual(($0 as? SchedulerAdmissionError)?.stableKey, "stale-input:apply-authority")
            }
            XCTAssertEqual(try apply().error?.code, "schedulerApplyRejected")
        }
    }

    func testControlOnlyClusterUsesTheControlRosterUUID() throws {
        try withStore { store, _ in
            let fixture = try Fixture(store: store, enrolled: false, now: Date().addingTimeInterval(-60))
            let roster = ClusterNodeRepository(store: fixture.store)
            let nodeID = fixture.identity.nodeUUID
            let taint = try NodeTaint(key: "dedicated", effect: .noSchedule)
            try roster.metadata.apply(.label(key: "zone", value: "east"), to: nodeID)
            try roster.metadata.apply(.setTaint(taint), to: nodeID)
            let snapshot = try fixture.snapshot()
            XCTAssertEqual(snapshot.input.nodes.map(\.nodeID), [nodeID])
            XCTAssertTrue(snapshot.exclusions.isEmpty)
            XCTAssertGreaterThan(try XCTUnwrap(snapshot.input.nodes.first).capacity["cpu"], 0)

            let config = URL(fileURLWithPath: fixture.store.path).deletingLastPathComponent().appendingPathComponent("hostwright.yaml")
            try Data("cluster".utf8).write(to: config)
            let coordinator = SchedulerPressureAuthorityCoordinator(
                probe: NominalPressureProbe(), repository: fixture.store.schedulerAdmissions, clock: { Date() }
            )
            let local = try LocalLifecycleScheduler.context(
                subjectID: "owner", store: fixture.store, configPath: config.path, pressure: coordinator
            ).refresh()
            XCTAssertEqual(local.labels["zone"], "east")
            XCTAssertEqual(local.taints, [taint])
            XCTAssertEqual(try XCTUnwrap(local.nodeMetadataDigest), snapshot.metadataDigests[nodeID])
        }
    }

    func testControlCapacityReportAtTheEndOfASecondIsCurrent() throws {
        try withStore { store, _ in
            let now = Date(timeIntervalSince1970: 1_800_000_000.99975)
            let fixture = try Fixture(store: store, enrolled: false, now: now)
            let snapshot = try fixture.snapshot()
            let report = try XCTUnwrap(snapshot.reports[fixture.identity.nodeUUID])
            XCTAssertEqual(report.pressure.observedAt, "2027-01-15T08:00:00Z")
        }
    }

    func testReportFromAnUnauthenticatedRosterNodeIsRejected() throws {
        try withFixture { fixture in
            XCTAssertThrowsError(try fixture.record(fixture.report(), as: UUID())) {
                XCTAssertEqual($0 as? ClusterNodeReportError, .unauthorizedNode)
            }
            XCTAssertNil(try fixture.snapshot().reports[fixture.worker])
        }
    }

    func testStandaloneRetainsLegacyNodeAndPersistedCapacity() throws {
        try withStore { store, root in
            let config = root.appendingPathComponent("hostwright.yaml")
            try Data("standalone".utf8).write(to: config)
            let repository = store.schedulerAdmissions
            let pressure = SchedulerPressureAuthorityCoordinator(
                probe: SchedulerMacOSHostPressureProbe(), repository: repository, clock: { Date() }
            )
            let context = LocalLifecycleScheduler.context(
                subjectID: "owner", store: store, configPath: config.path, pressure: pressure
            )
            let legacyID = try XCTUnwrap(UUID(uuidString: HostwrightResourceUUID.legacy(
                kind: "scheduler-node", identifier: "local-mac"
            )))
            let first = try context.refresh()
            let second = try context.refresh()
            XCTAssertEqual(first.capacity.nodeID, legacyID)
            XCTAssertEqual(first.capacity.generation, 1)
            XCTAssertEqual(second.capacity, first.capacity)
            XCTAssertEqual(try repository.nodeCapacity(nodeID: legacyID), first.capacity)
            XCTAssertEqual(try repository.hostPressure(nodeID: legacyID), second.pressure)
            XCTAssertEqual(first.labels, ["hostwright.io/node": "local", "hostwright.io/architecture": "arm64"])
        }
    }

    private func withFixture(enrolled: Bool = true, _ run: (Fixture) throws -> Void) throws {
        try withStore { store, _ in try run(Fixture(store: store, enrolled: enrolled)) }
    }

    private func withStore(_ run: (SQLiteStateStore, URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("v331-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SQLiteStateStore(path: root.appendingPathComponent("state.sqlite").path)
        try store.migrate()
        try run(store, root)
    }

    private struct Fixture {
        static let leaf = String(repeating: "a", count: 64)
        let store: SQLiteStateStore
        let identity: ClusterNodeRepository.ControlIdentity
        let authority: ClusterWorkerRemovalAuthority
        let now: Date
        let worker = UUID()
        let project = UUID().uuidString.lowercased()

        init(store: SQLiteStateStore, enrolled: Bool, now: Date = Date(timeIntervalSince1970: 1_800_000_000)) throws {
            self.store = store
            self.now = now
            _ = try ClusterControlIdentityRepository(store: store).initialize(
                productVersion: HostwrightIdentity.version, hasPersistedCredentials: { false }, recover: { _, _ in nil },
                create: { cluster, node in
                    try ClusterControlCertificate(clusterUUID: cluster, nodeUUID: node, generation: 1, authorityDER: Data([1, 2, 3]))
                }
            )
            identity = try XCTUnwrap(ClusterNodeRepository(store: store).localControlIdentity())
            authority = try XCTUnwrap(ClusterWorkerRemovalRepository(store: store).controlAuthority())
            if enrolled {
                try store.withValidatedConnection { connection in
                    try connection.run("""
                        INSERT INTO cluster_nodes (node_uuid, name, role, condition, versions_json, address,
                            certificate_generation, leaf_expires_at_ms, server_certificate_sha256, client_certificate_sha256)
                        VALUES (?, 'worker', 'worker', 'Unknown', '{}', '192.0.2.10:4431', 1, ?, ?, ?)
                        """, bindings: [.text(worker.uuidString.lowercased()), .int64(Int64(now.timeIntervalSince1970 * 1_000) + 60_000),
                                        .text(Self.leaf), .text(String(repeating: "b", count: 64))])
                }
            }
        }

        func input(cpu: Int64, controlHostNodeID: UUID? = nil) throws -> SchedulerEngineInput {
            let request = try ResourceVector(["cpu": cpu, "memory": 256 * 1_024 * 1_024])
            let callerNode = try SchedulerNode(snapshot: NodePlacementSnapshot(
                nodeID: UUID(), capacity: request, allocation: .zero, architecture: "arm64",
                runtime: "1.0.0", provider: "apple-container-cli"
            ))
            return try SchedulerEngineInput(pendingWorkloads: [SchedulerWorkload(
                requirements: WorkloadPlacementRequirements(
                    workloadID: UUID(), request: request, limit: request,
                    requiredCapabilities: controlHostNodeID == nil ? [] : SchedulerControlHostFeature.allCases.map(\.rawValue),
                    controlHostNodeID: controlHostNodeID
                ),
                priority: 0, subjectID: "owner", projectID: project
            )], nodes: [callerNode])
        }

        func snapshot(cpu: Int64 = 1, offset: TimeInterval = 0, controlHostNodeID: UUID? = nil) throws -> SchedulerPlanningSnapshot {
            try snapshot(input: input(cpu: cpu, controlHostNodeID: controlHostNodeID), at: now.addingTimeInterval(offset))
        }

        func snapshot(input: SchedulerEngineInput, at time: Date) throws -> SchedulerPlanningSnapshot {
            let pressure = SchedulerPressureAuthorityCoordinator(
                probe: NominalPressureProbe(), repository: store.schedulerAdmissions, clock: { time }
            )
            return try ClusterLifecycleSchedulerNodes(store: store).snapshot(
                input: input, identity: identity, provider: "apple-container-cli", runtime: "1.0.0",
                now: time, pressure: pressure
            )
        }

        func record(_ report: ClusterNodeCapacityReport, as nodeID: UUID? = nil) throws {
            try ClusterNodeRepository(store: store).recordWorkerReport(
                report, authenticatedWorker: .init(
                    clusterUUID: authority.clusterUUID, nodeUUID: nodeID ?? worker,
                    certificateGeneration: authority.authorityGeneration, authoritySHA256: authority.authoritySHA256,
                    presentedLeaf: .server(Self.leaf)
                ), authority: authority, now: now
            )
        }

        func report(
            generation: Int64 = 1, cores: Int64 = 8, productVersion: String? = HostwrightIdentity.version
        ) throws -> ClusterNodeCapacityReport {
            let timestamp = ISO8601DateFormatter().string(from: now)
            return try ClusterNodeCapacityReport(
                capacity: SchedulerNodeCapacitySnapshot(
                    nodeID: worker, capacity: ResourceVector(["cpu": cores, "memory": 4_294_967_296]),
                    generation: generation, observedAt: timestamp
                ),
                pressure: SchedulerHostPressureRecord(
                    nodeID: worker, posture: SchedulerHostPosture(), generation: generation, observedAt: timestamp,
                    evidenceDigest: String(repeating: "d", count: 64),
                    policyState: SchedulerHostPressurePolicyState(
                        version: SchedulerHostPressurePolicyState.currentVersion, reasonCodes: [.allowed],
                        nextHysteresisState: SchedulerHostPressureHysteresisState(
                            posture: .allowed, consecutiveClearObservations: 0,
                            version: SchedulerHostPressurePolicyState.currentVersion
                        )
                    )
                ), productVersion: productVersion
            )
        }
    }
}

private struct NominalPressureProbe: HostPressureProbe {
    func sample(at observationTime: Date) -> HostPressureSample {
        HostPressureSample(observedAt: observationTime)
    }
}
