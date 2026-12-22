import Foundation
import HostwrightRuntime
import XCTest

#if HOSTWRIGHT_TEST_RUNTIME
import CryptoKit
import HostwrightCLI
import HostwrightControlPlane
import HostwrightScheduler
import HostwrightCore
import HostwrightDaemonCore
import HostwrightCluster
import HostwrightManifest
import HostwrightPolicy
import HostwrightReconciler
import HostwrightStorage
@testable import HostwrightDaemon
@testable import HostwrightState
extension TestRuntimeFlavorTests {
    private var baseline: String { "hostwright-proof-workload@sha256:" + String(repeating: "a", count: 64) }
    private var candidate: String { "hostwright-proof-workload@sha256:" + String(repeating: "b", count: 64) }

    private func approve(_ images: [String], home: URL) throws {
        let file = home.appendingPathComponent(RecordingRolloutHelper.filename)
        try JSONEncoder().encode(images).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    func testRecordingRolloutRequiresTwoDistinctPrivatePins() async throws {
        let home = try makeNodeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        XCTAssertNil(try RecordingRolloutHelper(home: home, services: .init()))
        for images in [[baseline], [baseline, baseline], [baseline, "hostwright-proof-workload:latest"]] {
            try approve(images, home: home)
            XCTAssertThrowsError(try RecordingRolloutHelper(home: home, services: .init()))
        }
        try approve([baseline, candidate], home: home)
        let helper = try XCTUnwrap(RecordingRolloutHelper(home: home, services: .init()))
        do {
            _ = try await helper.localImageEvidence(.init(reference: "hostwright-proof-workload@sha256:" + String(repeating: "d", count: 64)))
            XCTFail("Unapproved image was accepted.")
        } catch ContainerizationHelperBackendError.rejected {}
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: home.appendingPathComponent(RecordingRolloutHelper.filename).path)
        XCTAssertThrowsError(try RecordingRolloutHelper(home: home, services: .init()))
    }

    func testRolloutResumesAfterStopAndRemovesOnlyThePromotedInstance() async throws {
        let server = try LoopbackService()
        let expected = "GET /readyz HTTP/1.1\r\nHost: 127.0.0.1:\(server.port)\r\nConnection: close\r\n\r\n"
        let reply = "HTTP/1.1 200 OK\r\nContent-Length: 6\r\nConnection: close\r\n\r\nready\n"
        let serving = Task {
            while !Task.isCancelled {
                try await server.serve(banner: Data(), expected: Data(expected.utf8), reply: Data(reply.utf8))
            }
        }
        defer { serving.cancel() }
        let home = try makeNodeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let project = UUID()
        try approve([baseline, candidate], home: home)
        let services = home.appendingPathComponent(RecordingServiceMap.filename)
        try JSONEncoder().encode([RecordingServiceMap.Entry(projectUUID: project, service: "web", port: 8080, localPort: server.port)]).write(to: services)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: services.path)
        let arguments = try nodeArguments(home, iterations: 1) + [
            "--role", "worker", "--cluster-bind-interface", "lo0", "--cluster-bind-address", "127.0.0.1",
            "--cluster-bind-port", "8443", "--cluster-allow-peer", "127.0.0.1/32",
        ]
        let node = try HostwrightTestRuntimeCommand.node(arguments: arguments)
        let recordedRuntime = try await node.environment.runtimeAdapterForProvider(.appleContainerization).metadata()
        XCTAssertEqual(recordedRuntime.runtimeName, HostwrightTestRecordingRuntime.providerID.rawValue)
        XCTAssertEqual(recordedRuntime.providerID, .appleContainerization)
        let store = SQLiteStateStore(configuration: node.configuration.stateStoreConfiguration)
        try store.migrate()
        let worker = UUID()
        let control = UUID()
        let cluster = UUID()

        let operation = UUID()
        let authorityDER = Data([1, 2, 3])
        let authoritySHA256 = SHA256.hash(data: authorityDER).map { String(format: "%02x", $0) }.joined()
        let now = Int64(Date().timeIntervalSince1970 * 1_000)
        let invitation = ClusterEnrollmentInvitation(tokenID: UUID(), clusterUUID: cluster, controlNodeUUID: control,
            workerNodeUUID: worker, nodeName: "proof-worker", nodeAddress: "127.0.0.1:8443", authoritySHA256: authoritySHA256,
            authorityGeneration: 1, issuedAtMilliseconds: now, expiresAtMilliseconds: now + ClusterEnrollmentInvitation.lifetimeMilliseconds)
        let membership = ClusterWorkerMembershipRepository(store: store)
        try membership.prepare(invitation) { XCTAssertTrue($0) }
        try membership.install(invitation, membershipEpoch: 1, serverSHA256: String(repeating: "e", count: 64),
            clientSHA256: String(repeating: "c", count: 64), expiresAtMilliseconds: now + 60_000,
            authorityDER: authorityDER, activateCredentials: {})
        let authority = try ClusterWorkerAssignmentAuthority(clusterUUID: cluster, nodeUUID: worker, controlNodeUUID: control,
            caSHA256: authoritySHA256, certificateGeneration: 1, membershipEpoch: 1, controlRelease: HostwrightIdentity.version,
            expiresAt: Date().addingTimeInterval(60))
        let manifest = try ManifestCanonicalEncoder.encode(ManifestValidator.validated(#"""
            version: 3
            project: hostwright-proof-s8
            imagePolicy: require-digest
            services:
              web:
                image: \#(baseline)
                platform: {os: linux, architecture: arm64}
                command: ["python3", "-B", "/opt/hostwright-proof/cluster-proof-workload.py", "--bind", "0.0.0.0", "--port", "8080"]
                probes:
                  readiness:
                    exec: ["python3", "-B", "-c", "from urllib.request import urlopen; assert urlopen('http://127.0.0.1:8080/readyz', timeout=2).read() == b'ready\\n'"]
                    timeout: 7s
                    interval: 10s
                env: {HOSTWRIGHT_PROOF_CHALLENGE: "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"}
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
                replicas: 2
                update: {strategy: rolling, maxSurge: 0, maxUnavailable: 1}
                scheduling:
                  disruption: {minAvailable: 1}
                  requiredAffinity:
                    - {key: hostwright.io/node, operator: in, values: [control, proof-worker]}
                  topologySpread:
                    - {topologyKey: hostwright.io/node, maxSkew: 1, whenUnsatisfiable: do-not-schedule}
            """#))
        func metadata(_ id: UUID, _ name: String) throws -> ClusterPlacementMap.NodeMetadata {
            .init(try NodePlacementSnapshot(nodeID: id, capacity: ResourceVector(["cpu": 2]), allocation: .zero,
                architecture: "arm64", runtime: "linux-vm", provider: "apple-containerization", labels: ["hostwright.io/node": name]))
        }
        let placements = try ClusterPlacementMap(projectUUID: project, replicas: [
            .init(serviceName: "web", replicaIndex: 0, nodeUUID: control, epoch: 1),
            .init(serviceName: "web", replicaIndex: 1, nodeUUID: worker, epoch: 1),
        ], nodeMetadata: [metadata(worker, "proof-worker"), metadata(control, "control")])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let inputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: manifest,
            canonicalPlacementMapJSON: String(decoding: encoder.encode(placements), as: UTF8.self))
        let offer = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: project, generation: 1,
            fencingToken: UUID(), inputs: inputs)
        let request = try ClusterWorkerPlanSliceRequest(targetNodeUUID: worker, operationUUID: operation, offer: offer,
                command: .up, timeoutSeconds: 20, parallelism: 1, assignmentGenerations: [worker: 1, control: 1], runtimeProvider: .containerization)
        let preview = LifecycleCLIOptions(command: .up, stateDatabasePath: store.path, dryRun: true,
                                          runtimeProvider: .containerization, timeoutSeconds: request.timeoutSeconds, parallelism: request.parallelism)
        let plan = try ClusterWorkerLifecyclePlanning(environment: node.environment).preview(options: preview, offer: offer,
            operationUUID: operation, assignmentGenerations: request.assignmentGenerations, authority: authority)
        XCTAssertTrue(plan.nodes.contains { $0.action == .create })
        let subject = "mixed-recording-operator"
        let peer = CodeIdentity(teamIdentifier: "TESTTEAM01", signingIdentifier: "hostwright-mixed-recording",
            codeDirectoryHash: String(repeating: "a", count: 40), validationMode: .installedRequirement)
        let timestamp = ISO8601DateFormatter().string(from: Date())
        try store.controlIdentities.bootstrap(.init(subjectID: subject, userID: 501, codeIdentity: peer,
            declaredBySubjectID: subject, declaredAt: timestamp, updatedAt: timestamp))
        try store.rbac.bootstrapDefaultRolesAndOwner(subjectID: subject, timestamp: timestamp)
        let run = LifecycleCLIOptions(command: .up, stateDatabasePath: store.path, confirmationPlanSHA256: plan.planSHA256,
            dryRun: false, runtimeProvider: .containerization, timeoutSeconds: request.timeoutSeconds, parallelism: request.parallelism)
        let executor = DaemonWorkerLifecycleExecution(store: store, environment: node.environment,
            pressureProbe: NominalWorkerPressure())
        let result = try await executor.execute(request, confirmation: plan.planSHA256, options: run, authority: authority,
            requireLiveSession: {})
        XCTAssertEqual(result.status, .succeeded)
        let reservations = try store.schedulerAdmissions.activeReservations()
        XCTAssertEqual(reservations.map(\.status), [.committed])
        let binding = try XCTUnwrap(ClusterWorkerAssignmentJournal(store: store).current(project: project)?.binding)
        let placement = try XCTUnwrap(placements.replicas.first { $0.nodeUUID == worker })
        let target = try ClusterDependencyTarget(projectUUID: project, nodeUUID: worker,
            placementID: XCTUnwrap(UUID(uuidString: placement.placementID(projectUUID: project))), placementEpoch: 1, assignmentGeneration: 1)
        let collector = ClusterAssignedReadinessCollection(store: store, runtime: node.environment.runtimeAdapterForProvider,
            probe: { try await executor.readiness.sample($0) })
        let facts = try await collector.collect([target], binding: binding, operationUUID: operation, authority: authority)
        let observation = try XCTUnwrap(facts.first)
        XCTAssertEqual(observation.state, .ready)
        let resource = try XCTUnwrap(observation.resourceUUID)
        let canonical = manifest.replacingOccurrences(of: baseline, with: candidate)
        let preparedRequest = try ClusterWorkerRollingUpdatePlanRequest(binding: binding, observation: observation, canonicalManifest: canonical)
        let first = try await ClusterWorkerRollingUpdatePlanning.plan(preparedRequest, authority: authority, store: store,
            runtime: node.environment.runtimeAdapterForProvider)
        let controlAuthority = ClusterWorkerRemovalAuthority(clusterUUID: cluster, controlNodeUUID: control, membershipEpoch: 1,
            authorityGeneration: 1, authoritySHA256: authoritySHA256)
        let operationEntry = ClusterInitialUpJournal.Entry(operationUUID: operation, projectUUID: project, planSHA256: authoritySHA256, inputs: inputs,
            options: .init(authority: controlAuthority, subject: "operator", timeoutSeconds: 20, parallelism: 1),
            assignments: [worker: binding], outcomes: [worker: .init(status: .executed)])
        let permit = ClusterDisruptionPermit(id: UUID(), operationUUID: operation, target: target, assignment: binding)
        let dispatch = ClusterDisruptionDispatch(permit: permit, authorizedAtMilliseconds: preparedRequest.observation.observedAtMilliseconds,
            previousObservationSequence: observation.sequence, previousResourceUUID: resource, replacementResourceUUID: first.replacementResourceUUID)
        let approval = try ClusterRollingUpdateApproval(operation: operationEntry, authority: controlAuthority,
            desiredManifestSHA256: SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined(),
            subjectID: "operator", operatorGeneration: 1, timeoutSeconds: 20, parallelism: 1, targets: [
                .init(placement: .init(serviceName: "web", replicaIndex: 1, nodeUUID: worker, epoch: 1),
                      assignment: binding, serverSHA256: String(repeating: "e", count: 64), workerPlanSHA256: first.planSHA256, previousResourceUUID: resource,
                      replacementResourceUUID: first.replacementResourceUUID)
            ])
        let wave = ClusterDisruptionPermitRepository.AuthorizedWave(approval: approval, targets: [
            .init(dispatch: dispatch, observation: preparedRequest.observation)
        ], expiresAtMilliseconds: dispatch.authorizedAtMilliseconds + 20_000)
        let authorization = try ClusterWorkerRolloutPreparation.Authorization(wave: wave, dispatch: dispatch)
        let prepared = try await ClusterWorkerRollingUpdatePlanning.prepare(preparedRequest, authorization: authorization,
            authority: authority, store: store, runtime: node.environment.runtimeAdapterForProvider, requireLiveSession: {})
        let runtime = try node.environment.runtimeAdapterForProvider(.appleContainerization)
        let execution = ClusterWorkerRolloutNativeExecution(store: store, environment: node.environment)
        async let stopping = execution.stop(authorization, authority: authority, requireLiveSession: {})
        let deadline = ContinuousClock.now + .seconds(6)
        var observedStop: ContinuousClock.Instant?
        while ContinuousClock.now < deadline {
            let snapshot = try await runtime.inventory()
            if snapshot.containers.contains(where: {
                $0.runtimeID == prepared.nativePredecessorUUID.uuidString.lowercased() && $0.lifecycle == .stopped
            }) {
                observedStop = .now
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        let stop = try await stopping
        XCTAssertEqual(stop, .stopped)
        let observed = try XCTUnwrap(observedStop)
        XCTAssertGreaterThanOrEqual(observed.duration(to: .now), .seconds(1))
        let reopened = try HostwrightTestRuntimeCommand.node(arguments: arguments)
        let recovered = DaemonWorkerLifecycleExecution(store: SQLiteStateStore(configuration: store.configuration),
            environment: reopened.environment, pressureProbe: NominalWorkerPressure())
        let resume = try ClusterWorkerRollingUpdateExecuteRequest(authorization, intent: .resumeOpened)
        let completed = try await recovered.executeRollingUpdate(resume, authority: authority, requireLiveSession: {})
        XCTAssertEqual(completed.status, .completed)
        let inventory = try await reopened.environment.runtimeAdapterForProvider(.appleContainerization).inventory()
        XCTAssertEqual(inventory.containers.count, 1)
        XCTAssertNotEqual(inventory.containers.first?.runtimeID, prepared.nativePredecessorUUID.uuidString.lowercased())
        XCTAssertEqual(inventory.containers.first?.ownership?.resourceUUID, first.replacementResourceUUID.uuidString.lowercased())
        let promoted = try XCTUnwrap(inventory.containers.first)
        let owner = try XCTUnwrap(promoted.ownership)
        let instance = try XCTUnwrap(UUID(uuidString: promoted.runtimeID))
        let helper = try XCTUnwrap(RecordingRolloutHelper(home: home, services: RecordingServiceMap.load(home: home)))
        for (id, command) in [(instance, ["/bin/true"]), (prepared.nativePredecessorUUID, ["python3", "-B", "-c",
            "from urllib.request import urlopen; assert urlopen('http://127.0.0.1:8080/readyz', timeout=2).read() == b'ready\\n'"])] {
            let endpoint = ContainerizationHelperInstancePayload(resourceIdentifier: promoted.name, runtimeInstanceUUID: id, expectedOwnership: owner)
            do {
                _ = try await helper.probeExec(.init(target: endpoint, arguments: command, timeoutSeconds: 2))
                XCTFail("A foreign instance or altered probe cannot use the stand-in.")
            } catch ContainerizationHelperBackendError.rejected {}
        }
        let replay = try await recovered.executeRollingUpdate(resume, authority: authority, requireLiveSession: {})
        XCTAssertEqual(replay.status, .completed)
        let after = try await reopened.environment.runtimeAdapterForProvider(.appleContainerization).inventory()
        XCTAssertEqual(after.containers, inventory.containers)
        func options(_ command: LifecycleCommandKind, _ confirmation: String? = nil) -> LifecycleCLIOptions {
            .init(command: command, stateDatabasePath: store.path, confirmationPlanSHA256: confirmation, dryRun: confirmation == nil,
                timeoutSeconds: request.timeoutSeconds, parallelism: request.parallelism)
        }
        let planner = ClusterWorkerLifecyclePlanning(environment: reopened.environment)
        let up = try offer.confirmed(nodePlanSHA256: plan.planSHA256)
        let schedule = try ClusterReplicaActionGraph(manifest: ManifestValidator.validated(manifest),
            placements: placements, controlNodeUUID: control).downReplicaSchedule().sha256()
        let down = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: project, generation: 2,
            fencingToken: UUID(), inputs: inputs)
        let downID = UUID()
        let generations: [UUID: Int64] = [worker: 2, control: 2]
        let stopPlan = try planner.previewDown(options: options(.down), offer: down, operationUUID: downID,
            assignmentGenerations: generations, predecessor: up, previousOperation: operation,
            scheduleSHA256: schedule, authority: authority)
        let stopRequest = try ClusterWorkerPlanSliceRequest(targetNodeUUID: worker, operationUUID: downID, offer: down,
            command: .down, timeoutSeconds: 20, parallelism: 1, assignmentGenerations: generations,
            down: .init(predecessor: up, previousOperationUUID: operation, scheduleSHA256: schedule, wave: 0))
        let stopped = try await recovered.execute(stopRequest, confirmation: stopPlan.planSHA256,
            options: options(.down, stopPlan.planSHA256), authority: authority, requireLiveSession: {})
        XCTAssertEqual(stopped.status, .succeeded)
        let stoppedBinding = try down.confirmed(nodePlanSHA256: stopPlan.planSHA256)
        let removeID = UUID()
        let removal = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: project, generation: 3,
            fencingToken: UUID(), inputs: inputs)
        let next: [UUID: Int64] = [worker: 3, control: 3]
        let removePlan = try planner.previewRemoval(options: options(.rm), offer: removal, operationUUID: removeID,
            assignmentGenerations: next, down: stoppedBinding, downOperation: downID, authority: authority)
        let removeRequest = try ClusterWorkerPlanSliceRequest(targetNodeUUID: worker, operationUUID: removeID, offer: removal,
            command: .remove, timeoutSeconds: 20, parallelism: 1, assignmentGenerations: next,
            removal: .init(predecessor: stoppedBinding, previousOperationUUID: downID))
        let removed = try await recovered.execute(removeRequest, confirmation: removePlan.planSHA256,
            options: options(.rm, removePlan.planSHA256), authority: authority, requireLiveSession: {})
        XCTAssertEqual(removed.status, .succeeded)
        let retry = try await recovered.execute(removeRequest, confirmation: removePlan.planSHA256,
            options: options(.rm, removePlan.planSHA256), authority: authority, requireLiveSession: {})
        XCTAssertEqual(retry.status, .alreadySucceeded)
        let final = try await reopened.environment.runtimeAdapterForProvider(.appleContainerization).inventory()
        XCTAssertTrue(final.containers.isEmpty)
        XCTAssertTrue(try store.schedulerAdmissions.activeReservations().isEmpty)
    }
}
#endif
