import CryptoKit
import Foundation
import HostwrightCLI
@testable import HostwrightCluster
import HostwrightCommandTransport
import HostwrightControlPlane
import HostwrightCore
import HostwrightHealth
import HostwrightManifest
import HostwrightObservability
import HostwrightPolicy
import HostwrightReconciler
import Synchronization
import XCTest
@testable import HostwrightDaemon
@testable import HostwrightRuntime
@testable import HostwrightState

final class DaemonClusterRollingUpdatePreviewTests: XCTestCase {
    func testWorkerRolloutPlanStopsWhenAuditRevokesTheControlCredential() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let control = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        let workerStore = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        try control.migrate()
        try workerStore.migrate()
        let worker = try MeasuredWorkerLink(controlStore: control)
        let project = UUID()
        let operation = UUID()
        let previous = UUID()
        let digest = String(repeating: "a", count: 64)
        let binding = try ClusterAssignmentBinding(assignmentUUID: UUID(), projectUUID: project, generation: 1,
            fencingToken: UUID(), manifestSHA256: digest, placementMapSHA256: digest, nodePlanSHA256: digest)
        let target = try ClusterDependencyTarget(projectUUID: project, nodeUUID: worker.workerID, placementID: UUID(),
                                                 placementEpoch: 1, assignmentGeneration: 1)
        let observation = ClusterDependencyFact(clusterOperationUUID: operation, target: target, sequence: 1, state: .ready,
                                                 observedAtMilliseconds: 1, resourceUUID: previous, restartVerified: nil)
        let plan = ClusterWorkerRollingUpdatePlan(planSHA256: digest, previousResourceUUID: previous, replacementResourceUUID: UUID())
        let trail = TamperEvidentAuditTrail(store: workerStore, keyStore: InMemoryAuditSigningKeyStore())
        for outcome in ["accepted", "planned"] {
            let authorized = Mutex(true)
            let revoke = Mutex(false)
            let calls = Mutex(0)
            let hook = ClusterReadAuditHook(trail: trail) { event in
                if revoke.withLock({ $0 }), event.reasonCode == "cluster.rollout.plan.\(outcome)" {
                    authorized.withLock { $0 = false }
                }
            }
            try await worker.withTransport(workerStore: workerStore, planRollingUpdate: { _, _ in
                calls.withLock { $0 += 1 }
                return plan
            }, workerExecutionAudit: hook, workerCredentialIsCurrent: { authorized.withLock { $0 } }) { session, timeout, _, _ in
                let request = try ClusterWorkerRollingUpdatePlanRequest(binding: binding, observation: observation, canonicalManifest: "{}")
                let live = try await session.planRollingUpdate(request, timeout: timeout, authorize: {})
                XCTAssertEqual(live, plan)
                revoke.withLock { $0 = true }
                let next = try ClusterWorkerRollingUpdatePlanRequest(binding: binding, observation: observation, canonicalManifest: "{}")
                do {
                    _ = try await session.planRollingUpdate(next, timeout: timeout, authorize: {})
                    XCTFail("The worker returned a plan after its audit revoked the control credential.")
                } catch {
                    XCTAssertFalse(authorized.withLock { $0 })
                }
                XCTAssertEqual(calls.withLock { $0 }, outcome == "accepted" ? 1 : 2)
            }
        }
    }

    func testWorkerSealsTheExactNativePredecessorAndTheLocallyResolvedImage() async throws {
        try await verifyWorkerPreparation(expireBeforeClaim: false)
    }

    func testControlSealsAnExactNativePredecessorFromItsOwnJournal() async throws {
        try await verifyWorkerPreparation(expireBeforeClaim: false, onControl: true)
    }

    func testControlCLIConfirmsAndReplaysThePersistedWave() async throws {
        try await verifyWorkerPreparation(expireBeforeClaim: false, onControl: true, useCLI: true)
    }

    func testAnExpiredUnopenedRolloutCannotBeClaimedAfterClockRegression() async throws {
        try await verifyWorkerPreparation(expireBeforeClaim: true)
    }

    func testExpiryArchivesAnUnopenedPreparationWithoutReleasingItsTombstone() async throws {
        try await verifyWorkerPreparation(expireBeforeClaim: true, prepareBeforeExpiry: true)
    }

    private func verifyWorkerPreparation(
        expireBeforeClaim: Bool, prepareBeforeExpiry: Bool = false, onControl: Bool = false, useCLI: Bool = false
    ) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-worker-rollout-plan-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        try store.migrate()
        let project = onControl ? try XCTUnwrap(UUID(uuidString: HostwrightResourceUUID.legacy(kind: "project", identifier: "project-demo"))) : UUID()
        let operation = UUID()
        let fence = UUID()
        let resource = UUID()
        let instance = UUID()
        let authorityDER = Data([1, 2, 3])
        let localIdentity: ClusterControlIdentity?
        if onControl {
            localIdentity = try ClusterControlIdentityRepository(store: store).initialize(
                productVersion: HostwrightIdentity.version, hasPersistedCredentials: { false }, recover: { _, _ in nil },
                create: { cluster, node in
                    try ClusterControlCertificate(clusterUUID: cluster, nodeUUID: node, generation: 1, authorityDER: authorityDER)
                })
        } else {
            localIdentity = nil
        }
        let cluster = localIdentity?.clusterUUID ?? UUID()
        let control = localIdentity?.controlNodeUUID ?? UUID()
        let node = localIdentity?.controlNodeUUID ?? UUID()
        let fingerprint = SHA256.hash(data: authorityDER).map { String(format: "%02x", $0) }.joined()
        let serverLeaf = String(repeating: "a", count: 64)
        let now = Int64(Date().timeIntervalSince1970 * 1_000)
        let authority = try ClusterWorkerAssignmentAuthority(clusterUUID: cluster, nodeUUID: onControl ? UUID() : node, controlNodeUUID: control,
            caSHA256: fingerprint, certificateGeneration: 1, membershipEpoch: 1, controlRelease: HostwrightIdentity.version,
            expiresAt: Date().addingTimeInterval(60))
        let invitation = ClusterEnrollmentInvitation(tokenID: UUID(), clusterUUID: cluster, controlNodeUUID: control,
            workerNodeUUID: node, nodeName: "worker", nodeAddress: "127.0.0.1:4431", authoritySHA256: fingerprint, authorityGeneration: 1,
            issuedAtMilliseconds: now, expiresAtMilliseconds: now + ClusterEnrollmentInvitation.lifetimeMilliseconds)
        let membership = ClusterWorkerMembershipRepository(store: store)
        if !onControl {
            try membership.prepare(invitation) { XCTAssertTrue($0) }
            try membership.install(invitation, membershipEpoch: 1, serverSHA256: serverLeaf, clientSHA256: String(repeating: "c", count: 64),
                expiresAtMilliseconds: now + 60_000, authorityDER: authorityDER, activateCredentials: {})
        }
        let manifest = try ManifestValidator.validated("""
            version: 3
            project: demo
            services:
              web:
                image: local/web:v1
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
                update: {strategy: rolling, maxUnavailable: 1, maxSurge: 0}
            """)
        var desired = manifest
        desired.services[0].image = "local/web:v2"
        let replica = ClusterReplicaPlacement(serviceName: "web", replicaIndex: 0, nodeUUID: node, epoch: 1)
        let map = ClusterPlacementMap(projectUUID: project, replicas: [replica])
        let inputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: ManifestCanonicalEncoder.encode(manifest),
            canonicalPlacementMapJSON: String(decoding: ControlPlaneCanonicalJSON.encode(map), as: UTF8.self))
        let slice = try ManifestRuntimeMapper.mapClusterSlice(manifest, placements: map, nodeUUID: node, controlNodeUUID: control,
                                                            schedulerAdmissionValidated: true)
        let previous = try XCTUnwrap(slice.mapping.desiredState.services.first)
        let placement = try XCTUnwrap(slice.ownershipPlacements()[previous.identity])
        let name = previous.identity.managedResourceIdentifier
        let projectID = "project-demo"
        let provider = RuntimeProviderID.appleContainerization
        let stamp = ISO8601DateFormatter().string(from: Date())
        let owner = OwnershipRecord(id: UUID().uuidString.lowercased(), resourceIdentifier: name, resourceType: "container",
            projectID: projectID, serviceName: "web", runtimeAdapter: provider.rawValue, createdAt: stamp, observedAt: stamp,
            cleanupEligible: true, metadataJSONRedacted: "{}", identityVersion: RuntimeManagedResourceIdentity.currentVersion,
            resourceUUID: resource.uuidString.lowercased(), resourceGeneration: 1, projectResourceUUID: project.uuidString.lowercased(),
            fencingToken: fence.uuidString.lowercased(), clusterPlacement: placement)
        try store.desiredStates.registerProjectForAdmission(.init(id: projectID, name: "demo", manifestPath: nil, manifestHash: inputs.manifestSHA256,
            createdAt: stamp, updatedAt: stamp, resourceUUID: project.uuidString.lowercased(), manifestVersion: HostwrightContractVersions.manifest,
            mutationProvider: provider.rawValue, providerGeneration: 1))
        try store.ownership.upsert(owner)
        let native = RuntimeInventoryContainer(runtimeID: instance.uuidString.lowercased(), name: name, imageReference: previous.image,
            lifecycle: .running, health: .init(availability: .available, state: .healthy),
            labels: RuntimeManagedResourceIdentity.labels(for: previous.identity).map { .init(key: $0.key, value: $0.value) },
            ownership: .init(resourceUUID: owner.resourceUUID, projectUUID: project.uuidString.lowercased(), resourceGeneration: 1,
                             projectGeneration: 1, providerID: provider, providerGeneration: 1, fencingToken: owner.fencingToken),
            initConfiguration: .init(executable: "/bin/true", arguments: [], environment: []), ports: [], mounts: [], networks: [], services: [])
        let runtime = try RolloutPlanningRuntime(container: native)
        let snapshot = try await runtime.capabilitySnapshot()
        let create = try LifecyclePlanNode(key: "web.create", action: .create, serviceName: "web", resourceIdentifier: name,
            resourceUUID: owner.resourceUUID, resourceGeneration: 1, fencingToken: owner.fencingToken,
            desiredSpecificationJSONRedacted: LifecycleRevisionCodec.redactedDesiredJSON(for: previous), clusterPlacement: placement)
        let prior = try LifecyclePlan(command: .up, projectID: projectID, projectName: "demo", projectResourceUUID: project.uuidString.lowercased(),
            projectGeneration: 1, providerID: provider, providerGeneration: 1, manifestSHA256: inputs.manifestSHA256, observationSHA256: fingerprint,
            capabilitySHA256: snapshot.canonicalSHA256, nodes: [create], clusterScope: .init(nodeUUID: node, assignmentGeneration: 1,
                placementMapSHA256: inputs.placementMapSHA256, fencingToken: fence, operationUUID: operation, remoteGates: []))
        let offer = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: project, generation: 1, fencingToken: fence, inputs: inputs)
        let binding = try offer.confirmed(nodePlanSHA256: prior.planSHA256)
        let journal = ClusterWorkerAssignmentJournal(store: store)
        if !onControl { _ = try journal.accept(binding, inputs: inputs, operationUUID: operation, authority: authority) }
        let group = try OperationGroupRecord(id: UUID().uuidString.lowercased(), operationID: operation.uuidString.lowercased(), groupKind: "lifecycle-v1",
            projectID: projectID, serviceName: nil, plannedActionType: "up", status: .succeeded, groupIdempotencyKey: prior.planSHA256,
            planHash: prior.planSHA256, checkpoint: "verified", lockOwner: nil, lockExpiresAt: nil, rollbackAvailable: false,
            manualRecoveryHintRedacted: "", createdAt: stamp, updatedAt: stamp, metadataJSONRedacted: "{}", fencingToken: owner.fencingToken,
            intentJSONRedacted: LifecyclePersistedIntentCodec.encode(prior))
        try store.withValidatedConnection { try store.operationGroups.insert(group, on: $0) }
        let target = try ClusterDependencyTarget(projectUUID: project, nodeUUID: node, placementID: placement.placementID,
                                                 placementEpoch: 1, assignmentGeneration: 1)
        let canonical = try ManifestCanonicalEncoder.encode(desired)
        let helperRoot = URL(fileURLWithPath: "/tmp/hwr-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: helperRoot) }
        func makeNativeEnvironment(_ canonicalPlan: String) async throws -> (CLIEnvironment, RolloutNativeStopProbe) {
            try FileManager.default.createDirectory(at: helperRoot, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let helper = helperRoot.appendingPathComponent("hostwright-containerization-helper")
            let configurationFile = helperRoot.appendingPathComponent("containerization-helper.json")
            XCTAssertTrue(FileManager.default.createFile(atPath: helper.path, contents: Data("fixture".utf8), attributes: [.posixPermissions: 0o700]))
            XCTAssertTrue(FileManager.default.createFile(atPath: configurationFile.path, contents: Data("{}".utf8), attributes: [.posixPermissions: 0o600]))
            let configuration = try ContainerizationHelperClientConfiguration(executableURL: helper, configurationURL: configurationFile,
                runtimeDirectoryURL: helperRoot.appendingPathComponent("runtime", isDirectory: true))
            let decoded = try JSONDecoder().decode(LifecyclePlan.self, from: Data(canonicalPlan.utf8))
            let candidate = try XCTUnwrap(decoded.nodes.first { $0.action == .create })
            let revision = try LifecycleRevisionCodec.decodeRedactedDesiredJSON(candidate.desiredSpecificationJSONRedacted)
            let tagEvidence = useCLI ? try await runtime.localImageEvidence(for: "local/web:v2") : nil
            let probe = try await RolloutNativeStopProbe(container: native, snapshot: snapshot,
                evidence: runtime.localImageEvidence(for: revision.image), tagEvidence: tagEvidence)
            let transport = ContainerizationHelperClientTransport { frame, _, _, _ in
                try await probe.exchange(frame)
            }
            let launcher = ContainerizationHelperProcessLauncher { _ in
                XCTFail("Native rollout test must use its local framed helper fixture.")
                throw ClusterAssignmentStateError.invalidAuthority
            }
            let runtimeAdapter = AppleContainerizationRuntimeAdapter(client: .init(configuration: configuration, launcher: launcher, transport: transport))
            var workerEnvironment = CLIEnvironment.live
            workerEnvironment.runtimeAdapterForProvider = { _ in runtimeAdapter }
            return (workerEnvironment, probe)
        }
        if onControl {
            let controller = ClusterInitialUpJournal(store: store)
            let membership = try XCTUnwrap(ClusterWorkerRemovalRepository(store: store).controlAuthority())
            let code = CodeIdentity(teamIdentifier: "TESTTEAM01", signingIdentifier: "local-rollout-fixture",
                codeDirectoryHash: String(repeating: "a", count: 40), validationMode: .installedRequirement)
            try store.controlIdentities.bootstrap(.init(subjectID: "operator", userID: 501, codeIdentity: code,
                declaredBySubjectID: "operator", declaredAt: stamp, updatedAt: stamp))
            try ClusterControlCapacitySampler(store: store).sample()
            let status = try XCTUnwrap(ClusterNodeRepository(store: store).load(nameOrUUID: control.uuidString))
            let pin = ClusterNodeRepository.PlacementPin(name: status.name, metadataDigest: try XCTUnwrap(status.placementMetadataDigest()),
                                                            report: try XCTUnwrap(status.capacity))
            _ = try controller.begin(operation: operation, project: project, planSHA256: fingerprint, inputs: inputs,
                options: .init(authority: membership, subject: "operator", timeoutSeconds: 20, parallelism: 1,
                    controlManifestPath: root.appendingPathComponent("hostwright.yaml").path),
                assignments: [control: binding], placementPins: [control: pin], authority: membership)
            try controller.record(operation: operation, project: project, node: control, outcome: .init(status: .executed), authority: membership)
            let assignment = try controller.requireControlAssignment(binding: binding, operation: operation, authority: membership)
            let repository = ClusterDependencyFactRepository(store: store)
            let time = Date()
            let fact = try repository.recordControlUp(target: target, state: .ready, resourceUUID: resource,
                assignment: assignment, observedAt: time, now: time, authority: membership)
            let request = try ClusterWorkerRollingUpdatePlanRequest(binding: binding, observation: fact, canonicalManifest: canonical)
            let first = try await ClusterWorkerRollingUpdatePlanning.planOnControl(request, authority: membership, store: store,
                runtime: { _ in runtime }, authorize: {})
            let replay = try await ClusterWorkerRollingUpdatePlanning.planOnControl(request, authority: membership, store: store,
                runtime: { _ in runtime }, authorize: {})
            XCTAssertEqual(first.response, replay.response)
            XCTAssertEqual(first.preparation, replay.preparation)
            XCTAssertEqual(first.response.previousResourceUUID, resource)
            XCTAssertNotEqual(first.response.previousResourceUUID, first.response.replacementResourceUUID)
            if useCLI {
                try store.rbac.bootstrapDefaultRolesAndOwner(subjectID: "operator", timestamp: stamp)
                let manifestPath = root.appendingPathComponent("hostwright.yaml")
                try canonical.write(to: manifestPath, atomically: true, encoding: .utf8)
                let actor = LocalSubject(identifier: "operator", userID: 501, codeIdentityHash: String(repeating: "a", count: 40))
                let (environment, probe) = try await makeNativeEnvironment(first.preparation.canonicalPlan)
                func run(_ phase: [String], store: SQLiteStateStore) async throws -> [String: Any] {
                    let arguments = ["update", manifestPath.path, "--cluster"] + phase + ["--parallelism", "1", "--json"]
                    guard case .lifecycle(let options) = try CLICommand.parse(arguments: arguments) else { throw ClosedSession.retired }
                    let route = try CLIControlRoute.classify(arguments: arguments)
                        .withAuthorizationScope(.init(projectIdentifier: project.uuidString.lowercased(), resourceIdentifier: nil))
                    let request = ControlRequestEnvelope(requestID: UUID().uuidString, operation: route.operation,
                        timeoutMilliseconds: 20_000, body: route.requestBody())
                    let auth = DaemonClusterInitialUpAuthorization(store: store, rbac: RBACAuthorizationEngine(repository: store.rbac),
                        admission: AdmissionPolicyEngine(repository: store.admission))
                    let lifecycle = DaemonClusterLifecycleCommand(store: store, links: DaemonClusterControlLinks(), authorization: auth,
                                                                   controlEnvironment: { _ in environment })
                    let result = try await lifecycle.run(options, text: canonical, subject: "operator", caller: .init(request: request, actor: actor))
                    XCTAssertEqual(result.exitCode, 0, result.standardOutput + result.standardError)
                    return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.standardOutput.utf8)) as? [String: Any])
                }
                let preview = try await run(["--dry-run"], store: store)
                let confirmation = try XCTUnwrap(preview["confirmationPlanSHA256"] as? String)
                let applied = try await run(["--confirm-plan", confirmation], store: store)
                XCTAssertEqual(applied["status"] as? String, "completed")
                let reopened = SQLiteStateStore(configuration: store.configuration)
                let replay = try await run(["--confirm-plan", confirmation], store: reopened)
                XCTAssertEqual(replay["status"] as? String, "completed")
                let final = try await run(["--dry-run"], store: reopened)
                XCTAssertEqual((final["wave"] as? [String: Any])?["status"] as? String, "unchanged")
                XCTAssertNil(final["confirmationPlanSHA256"])
                let deletes = await probe.deletes()
                let starts = await probe.starts()
                XCTAssertEqual(deletes, [instance])
                XCTAssertEqual(starts.count, 1)
                return
            }
            let latest = try repository.recordControlUp(target: target, state: .started, resourceUUID: resource,
                assignment: assignment, observedAt: time, now: time, authority: membership)
            do {
                _ = try await ClusterWorkerRollingUpdatePlanning.planOnControl(request, authority: membership, store: store,
                    runtime: { _ in runtime }, authorize: {})
                XCTFail("A superseded observation cannot seal a controller plan.")
            } catch ClusterDisruptionPermitError.invalidObservation {}
            XCTAssertEqual(try store.operationGroups.loadAll(), [group])
            XCTAssertEqual(try store.ownership.clusterContainers(projectUUID: project, nodeUUID: node), [owner])
            let entry = try XCTUnwrap(controller.load(project: project))
            let permits = ClusterDisruptionPermitRepository(store: store)
            let approval = try ClusterRollingUpdateApproval(operation: entry, authority: membership,
                desiredManifestSHA256: SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined(),
                subjectID: "operator", operatorGeneration: 1, timeoutSeconds: 20, parallelism: 1, targets: [
                    .init(placement: .init(serviceName: "web", replicaIndex: 0, nodeUUID: node, epoch: 1),
                          assignment: binding, serverSHA256: nil, workerPlanSHA256: first.response.planSHA256,
                          previousResourceUUID: resource, replacementResourceUUID: first.response.replacementResourceUUID,
                          controlPreparationSHA256: first.preparation.sha256())
                ])
            let confirmation = try approval.sha256()
            func activate(_ observation: ClusterDependencyFact, preparation: ClusterControlRolloutPreparation) throws
                -> ClusterDisruptionPermitRepository.AuthorizedWave {
                try permits.authorizeWave(approval: approval, confirmation: confirmation, desiredManifest: canonical,
                    operation: entry, authority: membership, observations: [.init(fact: observation, assignment: binding,
                        serverSHA256: nil, receivedAtMilliseconds: observation.observedAtMilliseconds)],
                    controlPreparations: [target.placementID: preparation], now: Date())
            }
            XCTAssertThrowsError(try activate(fact, preparation: first.preparation)) {
                XCTAssertEqual($0 as? ClusterDisruptionPermitError, .invalidObservation)
            }
            let wrong = ClusterControlRolloutPreparation(canonicalPlan: first.preparation.canonicalPlan, nativePredecessorUUID: UUID(),
                                                        retainedUpGroup: group, owner: owner)
            XCTAssertThrowsError(try activate(latest, preparation: wrong)) {
                XCTAssertEqual($0 as? ClusterDisruptionPermitError, .invalidScope)
            }
            XCTAssertEqual(try permits.unsettled(operation: entry, authority: membership, now: Date()), [])
            let wave = try activate(latest, preparation: first.preparation)
            let reopened = ClusterDisruptionPermitRepository(store: SQLiteStateStore(configuration: store.configuration))
            XCTAssertEqual(try reopened.authorizedWave(confirmation, operation: entry, authority: membership, now: Date()), wave)
            XCTAssertEqual(wave.targets.first?.controlPreparation, first.preparation)
            XCTAssertThrowsError(try ClusterWorkerRolloutPreparation.Authorization(wave: wave, dispatch: XCTUnwrap(wave.dispatches.first)))
            let dispatch = try XCTUnwrap(wave.dispatches.first)
            let (environment, probe) = try await makeNativeEnvironment(first.preparation.canonicalPlan)
            let stop = ClusterWorkerRolloutNativeExecution(store: store, environment: environment)
            do {
                _ = try await stop.startCandidateOnControl(wave: wave, dispatch: dispatch, operation: entry, authority: membership, authorize: {})
                XCTFail("An unopened stop cannot start a replacement.")
            } catch ClusterDisruptionPermitError.stalePermit {}
            let result = try await stop.stopOnControl(wave: wave, dispatch: dispatch, operation: entry,
                                                      authority: membership, budget: [], authorize: {})
            XCTAssertEqual(result, .stopped)
            let replayed = try await ClusterWorkerRolloutNativeExecution(store: SQLiteStateStore(configuration: store.configuration),
                environment: environment).stopOnControl(wave: wave, dispatch: dispatch, operation: entry,
                                                        authority: membership, budget: [], authorize: {})
            XCTAssertEqual(replayed, .stopped)
            let requests = await probe.stops()
            XCTAssertEqual(requests.map(\.runtimeInstanceUUID), [instance])
            let candidate = try await stop.startCandidateOnControl(wave: wave, dispatch: dispatch, operation: entry,
                                                                   authority: membership, authorize: {})
            guard case .running(let witness) = candidate else { return XCTFail("The approved local candidate must be running.") }
            XCTAssertEqual(witness.ownership.resourceUUID, dispatch.replacementResourceUUID.uuidString.lowercased())
            let reopenedExecutor = ClusterWorkerRolloutNativeExecution(store: SQLiteStateStore(configuration: store.configuration),
                                                                       environment: environment)
            let recovered = try await reopenedExecutor.startCandidateOnControl(wave: wave, dispatch: dispatch, operation: entry,
                                                                              authority: membership, authorize: {})
            XCTAssertEqual(recovered, candidate)
            let promoted = try await stop.retireOnControl(wave: wave, dispatch: dispatch, operation: entry, authority: membership, authorize: {})
            XCTAssertEqual(promoted, witness)
            let replayedPromotion = try await reopenedExecutor.retireOnControl(wave: wave, dispatch: dispatch, operation: entry,
                                                                                authority: membership, authorize: {})
            XCTAssertEqual(replayedPromotion, witness)
            let deletions = await probe.deletes()
            XCTAssertEqual(deletions, [instance])
            XCTAssertEqual(try reopened.unsettled(operation: entry, authority: membership, now: Date()), [])
            XCTAssertEqual(try reopened.completedReplacements(desiredManifestSHA256: approval.desiredManifestSHA256,
                operation: entry, authority: membership, now: Date()), [target.placementID: dispatch.replacementResourceUUID])
            XCTAssertEqual(try store.ownership.clusterContainers(projectUUID: project, nodeUUID: control).map(\.resourceUUID),
                           [witness.ownership.resourceUUID])
            XCTAssertEqual(try replacementEvents(store).map(\.rolloutPermitUUID), [dispatch.permit.id])
            let readiness = ClusterAssignedReadinessCollection(store: store, runtime: environment.runtimeAdapterForProvider)
            let expected = try XCTUnwrap(controller.projectStatus(project: project, authority: membership))
            let observed = try await readiness.observeControlReplicas([target], expected: expected, authority: membership, authorize: {})
            XCTAssertEqual(observed.first?.observation?.runtimeInstanceUUID, witness.instanceUUID)
            try await probe.replaceCandidateInstance()
            let foreign = try await readiness.observeControlReplicas([target], expected: expected, authority: membership, authorize: {})
            XCTAssertNil(foreign.first?.observation)
            let creates = await probe.creates()
            let starts = await probe.starts()
            XCTAssertEqual(creates, [witness.ownership.resourceUUID])
            XCTAssertEqual(starts, [witness.instanceUUID])
            return
        }
        func request(resource: UUID, sequence: Int64) throws -> ClusterWorkerRollingUpdatePlanRequest {
            let fact = ClusterDependencyFact(clusterOperationUUID: operation, target: target, sequence: sequence, state: .ready,
                observedAtMilliseconds: Int64(Date().timeIntervalSince1970 * 1_000), resourceUUID: resource, restartVerified: nil)
            return try .init(binding: binding, observation: fact, canonicalManifest: canonical)
        }
        func makePlan(resource: UUID, sequence: Int64, digest: Character = "b") async throws -> ClusterWorkerRollingUpdatePlan {
            let adapter = try RolloutPlanningRuntime(container: native, digest: digest)
            return try await ClusterWorkerRollingUpdatePlanning.plan(request(resource: resource, sequence: sequence),
                authority: authority, store: store, runtime: { _ in adapter })
        }
        let first = try await makePlan(resource: resource, sequence: 1)
        let repeatPlan = try await makePlan(resource: resource, sequence: 2)
        XCTAssertEqual(first, repeatPlan)
        XCTAssertEqual(first.previousResourceUUID, resource)
        XCTAssertNotEqual(first.replacementResourceUUID, resource)
        let drift = try await makePlan(resource: resource, sequence: 3, digest: "c")
        XCTAssertNotEqual(drift.planSHA256, first.planSHA256)
        XCTAssertNotEqual(drift.replacementResourceUUID, first.replacementResourceUUID)
        do {
            _ = try await makePlan(resource: UUID(), sequence: 4)
            XCTFail("A different resource must fail before worker planning.")
        } catch let error as ClusterAssignmentStateError {
            XCTAssertEqual(error, .staleAssignment)
        }
        XCTAssertEqual(try journal.current(project: project)?.binding, binding)
        XCTAssertEqual(try store.operationGroups.loadAll(), [group])
        XCTAssertEqual(try store.ownership.clusterContainers(projectUUID: project, nodeUUID: node), [owner])

        let preparedRequest = try request(resource: resource, sequence: 5)
        let controlAuthority = ClusterWorkerRemovalAuthority(clusterUUID: cluster, controlNodeUUID: control, membershipEpoch: 1,
            authorityGeneration: 1, authoritySHA256: fingerprint)
        let operationEntry = ClusterInitialUpJournal.Entry(operationUUID: operation, projectUUID: project, planSHA256: fingerprint, inputs: inputs,
            options: .init(authority: controlAuthority, subject: "operator", timeoutSeconds: 20, parallelism: 1),
            assignments: [node: binding], outcomes: [node: .init(status: .executed)])
        let permit = ClusterDisruptionPermit(id: UUID(), operationUUID: operation, target: target, assignment: binding)
        let dispatch = ClusterDisruptionDispatch(permit: permit, authorizedAtMilliseconds: preparedRequest.observation.observedAtMilliseconds,
            previousObservationSequence: 5, previousResourceUUID: resource, replacementResourceUUID: first.replacementResourceUUID)
        let approval = try ClusterRollingUpdateApproval(operation: operationEntry, authority: controlAuthority,
            desiredManifestSHA256: SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined(),
            subjectID: "operator", operatorGeneration: 1, timeoutSeconds: 20, parallelism: 1, targets: [
                .init(placement: .init(serviceName: "web", replicaIndex: 0, nodeUUID: node, epoch: 1),
                      assignment: binding, serverSHA256: serverLeaf, workerPlanSHA256: first.planSHA256, previousResourceUUID: resource,
                      replacementResourceUUID: first.replacementResourceUUID)
            ])
        let wave = ClusterDisruptionPermitRepository.AuthorizedWave(approval: approval, targets: [
            .init(dispatch: dispatch, observation: preparedRequest.observation)
        ], expiresAtMilliseconds: dispatch.authorizedAtMilliseconds + 20_000)
        let authorization = try ClusterWorkerRolloutPreparation.Authorization(wave: wave, dispatch: dispatch)
        if !expireBeforeClaim {
            let preparation = try ClusterWorkerRollingUpdatePrepareRequest(plan: preparedRequest, authorization: authorization)
            let preparationBytes = try ControlPlaneCanonicalJSON.encode(preparation)
            XCTAssertEqual(try ClusterWorkerRollingUpdatePlanWire.decodePreparation(preparationBytes), preparation)
            XCTAssertThrowsError(try ClusterWorkerRollingUpdatePlanWire.decodePreparation(preparationBytes + Data([32])))

            let execution = try ClusterWorkerRollingUpdateExecuteRequest(authorization, intent: .resumeOpened)
            let executionBytes = try ControlPlaneCanonicalJSON.encode(execution)
            let decoded = try ClusterWorkerRollingUpdateExecuteWire.decodeRequest(executionBytes)
            XCTAssertEqual(try ControlPlaneCanonicalJSON.encode(decoded), executionBytes)
            XCTAssertThrowsError(try ClusterWorkerRollingUpdateExecuteWire.decodeRequest(Data(executionBytes.dropLast())))
            XCTAssertThrowsError(try ClusterWorkerRollingUpdateExecuteWire.decodeRequest(
                executionBytes + Data(repeating: 32, count: 16_385 - executionBytes.count)
            ))
        }
        if expireBeforeClaim {
            let assignment = try XCTUnwrap(journal.current(project: project))
            let repository = ClusterWorkerRolloutPreparationRepository(store: store)
            let afterExpiry = Date(timeIntervalSince1970: Double(authorization.expiresAtMilliseconds + 1) / 1_000)
            if prepareBeforeExpiry {
                _ = try await ClusterWorkerRollingUpdatePlanning.prepare(preparedRequest, authorization: authorization, authority: authority,
                    store: store, runtime: { _ in runtime }, requireLiveSession: {})
            }
            XCTAssertNil(try repository.expiredUnopened(authorization, assignment: assignment, authority: authority, now: Date(), requireSession: {}))
            XCTAssertFalse(try repository.wasOpened(authorization, assignment: assignment, authority: authority, requireSession: {}))
            let proof = try XCTUnwrap(repository.expiredUnopened(authorization, assignment: assignment, authority: authority,
                                                                now: afterExpiry, requireSession: {}))
            XCTAssertEqual(proof.permitUUID, permit.id)
            let archived: [OperationStatus] = prepareBeforeExpiry ? [.abandoned] : []
            XCTAssertEqual(try store.operations.loadAll().map(\.status), archived)
            let reopened = SQLiteStateStore(configuration: store.configuration)
            XCTAssertEqual(try ClusterWorkerRolloutPreparationRepository(store: reopened)
                .expiredUnopened(authorization, assignment: assignment, authority: authority, now: afterExpiry, requireSession: {}), proof)
            do {
                _ = try await ClusterWorkerRollingUpdatePlanning.prepare(preparedRequest, authorization: authorization, authority: authority,
                    store: reopened, runtime: { _ in runtime }, requireLiveSession: {})
                XCTFail("A clock regression must not resurrect an expired approval.")
            } catch let error as ClusterDisruptionPermitError {
                XCTAssertEqual(error, .stalePermit)
            }
            XCTAssertEqual(try reopened.operations.loadAll().map(\.status), archived)
            return
        }
        let driftedRuntime = try RolloutPlanningRuntime(container: native, digest: "c")
        do {
            _ = try await ClusterWorkerRollingUpdatePlanning.prepare(preparedRequest, authorization: authorization, authority: authority,
                store: store, runtime: { _ in driftedRuntime }, requireLiveSession: {})
            XCTFail("Image drift must hold before the authorized plan is persisted.")
        } catch let error as ClusterAssignmentStateError {
            XCTAssertEqual(error, .staleAssignment)
        }
        XCTAssertTrue(try store.operations.loadAll().isEmpty)
        enum ClosedSession: Error { case retired }
        do {
            _ = try await ClusterWorkerRollingUpdatePlanning.prepare(preparedRequest, authorization: authorization, authority: authority,
                store: store, runtime: { _ in runtime }, requireLiveSession: { throw ClosedSession.retired })
            XCTFail("A retired session cannot persist a preparation.")
        } catch ClosedSession.retired {}
        XCTAssertTrue(try store.operations.loadAll().isEmpty)
        let prepared = try await ClusterWorkerRollingUpdatePlanning.prepare(preparedRequest, authorization: authorization, authority: authority,
            store: store, runtime: { _ in runtime }, requireLiveSession: {})
        XCTAssertEqual(prepared.nativePredecessorUUID, instance)
        XCTAssertEqual(try store.operations.loadAll().count, 1)
        let reopened = SQLiteStateStore(configuration: store.configuration)
        let restored = try await ClusterWorkerRollingUpdatePlanning.prepare(preparedRequest, authorization: authorization, authority: authority,
            store: reopened, runtime: { _ in throw ClosedSession.retired }, requireLiveSession: {})
        XCTAssertEqual(restored, prepared)
        XCTAssertEqual(try reopened.operations.loadAll().count, 1)
        XCTAssertEqual(try reopened.ownership.clusterContainers(projectUUID: project, nodeUUID: node), [owner])
        let assignment = try XCTUnwrap(journal.current(project: project))
        let claimTime = Date()
        let expiredAt = Date(timeIntervalSince1970: Double(authorization.expiresAtMilliseconds + 1) / 1_000)
        let repository = ClusterWorkerRolloutPreparationRepository(store: reopened)
        let inventory = try await runtime.inventory()
        XCTAssertThrowsError(try repository.claim(authorization, assignment: assignment, authority: authority,
            inventory: nil, now: claimTime, requireSession: {})) {
            XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
        }
        let (workerEnvironment, probe) = try await makeNativeEnvironment(prepared.canonicalPlan)
        let nativeStop = ClusterWorkerRolloutNativeExecution(store: reopened, environment: workerEnvironment)
        let firstResult = try await nativeStop.stop(authorization, authority: authority, requireLiveSession: {})
        XCTAssertEqual(firstResult, .stopped)
        let reopenedAgain = SQLiteStateStore(configuration: store.configuration)
        let repeated = try await ClusterWorkerRolloutNativeExecution(store: reopenedAgain, environment: workerEnvironment)
            .stop(authorization, authority: authority, requireLiveSession: {})
        XCTAssertEqual(repeated, .stopped)
        let assignedCandidate = try await nativeStop.startCandidate(authorization, authority: authority, requireLiveSession: {})
        guard case .running(let witness) = assignedCandidate else { return XCTFail("The exact candidate must run after the predecessor stop.") }
        XCTAssertEqual(witness.ownership.resourceUUID, dispatch.replacementResourceUUID.uuidString.lowercased())
        let recoveredCandidate = try await ClusterWorkerRolloutNativeExecution(store: reopenedAgain, environment: workerEnvironment)
            .startCandidate(authorization, authority: authority, requireLiveSession: {})
        XCTAssertEqual(recoveredCandidate, assignedCandidate)
        let starts = await probe.starts()
        XCTAssertEqual(starts, [witness.instanceUUID])
        let creates = await probe.creates()
        XCTAssertEqual(creates, [witness.ownership.resourceUUID])
        XCTAssertTrue(try replacementEvents(reopenedAgain).isEmpty)
        let firstRetirement = try await nativeStop.retirePredecessor(authorization, authority: authority, requireLiveSession: {})
        let retired = try XCTUnwrap(firstRetirement)
        XCTAssertEqual(retired.predecessorResourceUUID, resource)
        XCTAssertEqual(retired.candidate, witness)
        let restoredRetirement = try await ClusterWorkerRolloutNativeExecution(store: reopenedAgain, environment: workerEnvironment)
            .retirePredecessor(authorization, authority: authority, requireLiveSession: {})
        XCTAssertEqual(restoredRetirement, retired)
        let workerEvents = try replacementEvents(reopenedAgain)
        XCTAssertEqual(workerEvents.map(\.clusterOperationUUID), [operation])
        XCTAssertEqual(workerEvents.map(\.nodeUUID), [node])
        XCTAssertEqual(workerEvents.compactMap(\.rolloutPermitUUID), [dispatch.permit.id])
        let owners = try reopenedAgain.ownership.clusterContainers(projectUUID: project, nodeUUID: node)
        XCTAssertEqual(owners.map(\.resourceUUID), [witness.ownership.resourceUUID])
        XCTAssertEqual(owners.map(\.clusterPlacement), [placement])
        let deletions = await probe.deletes()
        XCTAssertEqual(deletions, [instance])
        let readiness = ClusterAssignedReadinessCollection(store: reopenedAgain, runtime: workerEnvironment.runtimeAdapterForProvider)
        let ready = try await readiness.collect([target], binding: binding, operationUUID: operation, authority: authority)
        XCTAssertEqual(ready.first?.state, .ready)
        XCTAssertEqual(ready.first?.resourceUUID, dispatch.replacementResourceUUID)
        try await probe.replaceCandidateInstance()
        let foreign = try await readiness.collect([target], binding: binding, operationUUID: operation, authority: authority)
        XCTAssertEqual(foreign.first?.state, .unavailable)
        let dispatched = await probe.stops()
        XCTAssertEqual(dispatched.map(\.runtimeInstanceUUID), [instance])
        let restarter = ClusterWorkerRolloutPreparationRepository(store: reopenedAgain)
        let claim = try restarter.claim(authorization, assignment: assignment, authority: authority, inventory: nil,
                                         now: expiredAt, requireSession: {})
        guard case .opened = claim else { return XCTFail("The exact native predecessor must authorize the first claim.") }

    }

    func testMinAvailableHoldsAndResumesBothConfirmedWaves() async throws {
        try await verifyAuthorizedRollout(disruption: "minAvailable: 1", verifyExpiry: true)
    }

    func testMaxUnavailableHoldsAndResumesBothConfirmedWaves() async throws {
        try await verifyAuthorizedRollout(disruption: "maxUnavailable: 1")
    }

    private func verifyAuthorizedRollout(disruption: String, verifyExpiry: Bool = false) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-rollout-preview-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        func store(_ name: String) throws -> SQLiteStateStore {
            let store = SQLiteStateStore(path: root.appendingPathComponent("\(name).sqlite").path)
            try store.migrate()
            return store
        }
        let control = try store("control")
        let workers = try MeasuredWorkerLink.makeWorkers(controlStore: control, count: 2)
        let authority = workers[0].authority
        let workerStores = try [store("first"), store("second")]
        let audit = TamperEvidentAuditTrail(store: control, keyStore: InMemoryAuditSigningKeyStore())
        let workerAudits = workerStores.map { TamperEvidentAuditTrail(store: $0, keyStore: InMemoryAuditSigningKeyStore()) }
        let project = try XCTUnwrap(UUID(uuidString: HostwrightResourceUUID.legacy(kind: "project", identifier: "project-rollout-preview")))
        let manifestText = """
            version: 3
            project: rollout-preview
            services:
              web:
                image: local/web:v1
                replicas: 2
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
                scheduling:
                  disruption: {\(disruption)}
                update:
                  strategy: rolling
                  maxUnavailable: 2
                  maxSurge: 0
            """
        let desired = manifestText.replacingOccurrences(of: "local/web:v1", with: "local/web:v2")
        let manifestPath = root.appendingPathComponent("rollout.yml")
        try desired.write(to: manifestPath, atomically: true, encoding: .utf8)
        let placements = ClusterPlacementMap(projectUUID: project, replicas: workers.enumerated().map {
            .init(serviceName: "web", replicaIndex: $0.offset, nodeUUID: $0.element.workerID, epoch: 1)
        })
        let inputs = try ClusterAssignmentRecoveryInputs(
            canonicalManifest: ManifestCanonicalEncoder.encode(ManifestValidator.validated(manifestText)),
            canonicalPlacementMapJSON: String(decoding: ControlPlaneCanonicalJSON.encode(placements), as: UTF8.self)
        )
        let plan = String(repeating: "a", count: 64)
        let operation = UUID()
        let bindings = try Dictionary(uniqueKeysWithValues: workers.map { worker in
            (worker.workerID, try ClusterAssignmentOffer(
                assignmentUUID: UUID(), projectUUID: project, generation: 1, fencingToken: UUID(), inputs: inputs
            ).confirmed(nodePlanSHA256: plan))
        })
        let owner = "rollout-preview-owner"
        let identityHash = String(repeating: "a", count: 40)
        let stamp = ISO8601DateFormatter().string(from: Date())
        try control.controlIdentities.bootstrap(.init(
            subjectID: owner, userID: 501,
            codeIdentity: .init(teamIdentifier: "TESTTEAM01", signingIdentifier: "rollout-fixture",
                                codeDirectoryHash: identityHash, validationMode: .installedRequirement),
            declaredBySubjectID: owner, declaredAt: stamp, updatedAt: stamp
        ))
        try control.rbac.bootstrapDefaultRolesAndOwner(subjectID: owner, timestamp: stamp)
        let actor = LocalSubject(identifier: owner, userID: 501, codeIdentityHash: identityHash)
        let authorizer = DaemonClusterInitialUpAuthorization(store: control, rbac: RBACAuthorizationEngine(repository: control.rbac),
                                                             admission: AdmissionPolicyEngine(repository: control.admission))
        let links = DaemonClusterControlLinks()
        let roster = ClusterNodeRepository(store: control)
        let removal = ClusterWorkerRemovalRepository(store: control)
        let journal = ClusterInitialUpJournal(store: control)
        let lifecycle = DaemonClusterLifecycleCommand(store: control, links: links, authorization: authorizer, auditRecorder: audit)
        let ageOfFirstWorker = Mutex<Int64>(0)
        let requests = Mutex(0)
        let workerPlans = Mutex(0)
        let preparations = Mutex(0)
        let observations = Mutex<[UUID: ClusterDependencyFact]>([:])
        let wrongPredecessor = Mutex(false)
        let detachSurvivor = Mutex(false)
        let resources = Dictionary(uniqueKeysWithValues: workers.map { ($0.workerID, UUID()) })
        let replacement = UUID()
        let secondReplacement = UUID()
        let replacements = [workers[0].workerID: replacement, workers[1].workerID: secondReplacement]
        let executedNodes = Mutex<Set<UUID>>([])
        let withholdExpiryProof = Mutex(true)
        let workerPlan = String(repeating: "b", count: 64)
        let canonicalDesired = try ManifestCanonicalEncoder.encode(ManifestValidator.validated(desired))

        func planUpdate(_ worker: MeasuredWorkerLink) -> @Sendable (ClusterWorkerRollingUpdatePlanRequest, ClusterSessionHandoff) throws
            -> ClusterWorkerRollingUpdatePlan
        {
            { request, handoff in
                XCTAssertEqual(handoff.nodeID, .init(uuid: authority.controlNodeUUID))
                XCTAssertEqual(request.binding, bindings[worker.workerID])
                XCTAssertEqual(request.observation.clusterOperationUUID, operation)
                XCTAssertEqual(request.observation.target.nodeUUID, worker.workerID)
                XCTAssertEqual(request.observation.resourceUUID, resources[worker.workerID])
                XCTAssertEqual(request.canonicalManifest, canonicalDesired)
                workerPlans.withLock { $0 += 1 }
                if detachSurvivor.withLock({ $0 }), let other = links.link(for: workers[1].workerID) {
                    links.discard(other)
                }
                let previous = wrongPredecessor.withLock { $0 } ? UUID() : try XCTUnwrap(resources[worker.workerID])
                return .init(planSHA256: workerPlan, previousResourceUUID: previous,
                    replacementResourceUUID: try XCTUnwrap(replacements[worker.workerID]))
            }
        }

        func observe(_ worker: MeasuredWorkerLink) -> @Sendable (ClusterWorkerReadinessCollection, ClusterSessionHandoff) throws -> [ClusterDependencyFact] {
            let isFirst = worker.workerID == workers[0].workerID
            return { request, _ in
                XCTAssertEqual(request.operationUUID, operation)
                XCTAssertEqual(request.binding, bindings[worker.workerID])
                XCTAssertEqual(request.targets.count, 1)
                let sequence = requests.withLock { count in count += 1; return count }
                let now = Int64(Date().timeIntervalSince1970 * 1_000)
                let age = isFirst ? ageOfFirstWorker.withLock { $0 } : 0
                let resource = executedNodes.withLock { $0.contains(worker.workerID) } ? replacements[worker.workerID] : resources[worker.workerID]
                let facts = request.targets.map {
                    ClusterDependencyFact(clusterOperationUUID: operation, target: $0, sequence: Int64(sequence), state: .ready,
                          observedAtMilliseconds: now - age, resourceUUID: resource, restartVerified: nil)
                }
                observations.withLock { $0[worker.workerID] = facts.first }
                return facts
            }
        }

        func register(_ worker: MeasuredWorkerLink, session: ClusterEnrolledHeartbeat.ControlSession, timeout: Duration) async throws
            -> ClusterNodeRepository.PlacementPin
        {
            let report = try await session.readCompatibleCapacity(timeout: timeout)
            let fingerprint = session.worker.certificateSHA256
            try roster.recordWorkerReport(report, authenticatedWorker: .init(
                clusterUUID: authority.clusterUUID, nodeUUID: worker.workerID, certificateGeneration: authority.authorityGeneration,
                authoritySHA256: session.worker.authorityCertificateSHA256, presentedLeaf: .server(fingerprint)
            ), authority: authority)
            try links.register(.init(
                target: .init(nodeUUID: worker.workerID, address: "127.0.0.1:4431", serverSHA256: fingerprint),
                authority: authority, session: session
            ), repository: removal)
            let node = try XCTUnwrap(roster.load(nameOrUUID: worker.workerID.uuidString))
            return .init(name: node.name, metadataDigest: try XCTUnwrap(node.placementMetadataDigest()), report: report)
        }

        let arguments = ["update", manifestPath.path, "--cluster", "--dry-run", "--parallelism", "2", "--json"]
        let route = try CLIControlRoute.classify(arguments: arguments)
        XCTAssertFalse(route.mutating)
        XCTAssertTrue(try CLIControlRoute.classify(arguments: ["update", "--cluster", "--confirm-plan", plan]).mutating)
        let scoped = route.withAuthorizationScope(.init(projectIdentifier: project.uuidString.lowercased(), resourceIdentifier: nil))
        let request = ControlRequestEnvelope(requestID: "update-preview", operation: route.operation,
                                             timeoutMilliseconds: 15_000, body: scoped.requestBody())
        var environment = CLIEnvironment.live.authorizingClusterLifecycle(as: owner, caller: .init(request: request, actor: actor))
        environment.localPathResolution = { _ in
            try HostwrightLocalPathResolver.resolve(explicitStateDatabasePath: control.path, homeDirectory: root.path, environment: [:])
        }
        environment.runClusterLifecycle = { options, text, subject, caller in
            try await lifecycle.run(options, text: text, subject: subject, caller: caller)
        }
        let commandEnvironment = environment
        let prepared = try XCTUnwrap(CLIControlCommandExecutor.prepare(request: request, environment: commandEnvironment))
        let foreign = route.withAuthorizationScope(.init(projectIdentifier: UUID().uuidString.lowercased(), resourceIdentifier: nil))
        let forgedRequest = ControlRequestEnvelope(requestID: "foreign-update-preview", operation: route.operation,
                                                    timeoutMilliseconds: 15_000, body: foreign.requestBody())
        XCTAssertThrowsError(try CLIControlCommandExecutor.prepare(request: forgedRequest, environment: environment))
        XCTAssertEqual(requests.withLock { $0 }, 0)
        func prepareUpdate(_ workerID: UUID) -> @Sendable (
            ClusterWorkerRollingUpdatePrepareRequest, ClusterSessionHandoff, @escaping @Sendable () throws -> Void
        ) throws -> ClusterWorkerRollingUpdatePlan {
            { request, handoff, requireSession in
                try requireSession()
                XCTAssertEqual(handoff.nodeID, .init(uuid: authority.controlNodeUUID))
                XCTAssertEqual(request.plan.canonicalManifest, canonicalDesired)
                XCTAssertEqual(request.authorization.planSHA256, workerPlan)
                XCTAssertEqual(request.authorization.dispatch.replacementResourceUUID, replacements[workerID])
                preparations.withLock { $0 += 1 }
                return .init(planSHA256: workerPlan, previousResourceUUID: request.authorization.dispatch.previousResourceUUID,
                             replacementResourceUUID: request.authorization.dispatch.replacementResourceUUID)
            }
        }

        func executeUpdate() -> @Sendable (
            ClusterWorkerRollingUpdateExecuteRequest, ClusterSessionHandoff, @escaping @Sendable () throws -> Void
        ) throws -> ClusterWorkerRollingUpdateExecuteResult {
            { request, handoff, requireSession in
                try requireSession()
                XCTAssertEqual(handoff.nodeID, .init(uuid: authority.controlNodeUUID))
                let dispatch = request.authorization.dispatch
                if request.intent == .verifyUnopenedExpiry, !withholdExpiryProof.withLock({ $0 }) {
                    return .init(status: .expiredUnopened, unopenedExpiry: .init(permitUUID: dispatch.permit.id,
                        authorizationSHA256: try request.authorization.receiptSHA256(),
                        recordedAtMilliseconds: request.authorization.expiresAtMilliseconds))
                }
                if request.intent != nil { return .init(status: .held) }
                let assignment = dispatch.permit.assignment
                let firstExecution = executedNodes.withLock { $0.insert(dispatch.permit.target.nodeUUID).inserted }
                XCTAssertTrue(firstExecution, "A confirmed wave may execute each worker only once.")
                let receipt = ClusterWorkerRolloutPreparationRepository.Retirement(candidate: .init(
                    instanceUUID: UUID(), resourceIdentifier: "candidate",
                    ownership: .init(resourceUUID: dispatch.replacementResourceUUID.uuidString.lowercased(),
                        projectUUID: assignment.projectUUID.uuidString.lowercased(), resourceGeneration: 2, projectGeneration: 1,
                        providerID: .appleContainerization, providerGeneration: 1, fencingToken: assignment.fencingToken.uuidString.lowercased())),
                    predecessorResourceUUID: dispatch.previousResourceUUID, retiredAtMilliseconds: dispatch.authorizedAtMilliseconds + 1
                )
                let fact = ClusterDependencyFact(clusterOperationUUID: dispatch.permit.operationUUID, target: dispatch.permit.target,
                    sequence: dispatch.previousObservationSequence + 1, state: .ready,
                    observedAtMilliseconds: receipt.retiredAtMilliseconds, resourceUUID: dispatch.replacementResourceUUID, restartVerified: nil)
                return .init(status: .completed, completion: .init(retirement: receipt, fact: fact))
            }
        }

        try await workers[0].withSession(
            workerStore: workerStores[0], planRollingUpdate: planUpdate(workers[0]),
            prepareRollingUpdate: prepareUpdate(workers[0].workerID), executeRollingUpdate: executeUpdate(),
            collectReadiness: observe(workers[0]), pressureProbe: RolloutPreviewPressure(), workerExecutionAudit: workerAudits[0]
        ) { first, timeout in
            let firstPin = try await register(workers[0], session: first, timeout: timeout)
            try await workers[1].withSession(workerStore: workerStores[1], planRollingUpdate: planUpdate(workers[1]), collectReadiness: observe(workers[1]),
                                             pressureProbe: RolloutPreviewPressure(), workerExecutionAudit: workerAudits[1]) { second, timeout in
                let secondPin = try await register(workers[1], session: second, timeout: timeout)
                _ = try journal.begin(
                    operation: operation, project: project, planSHA256: plan, inputs: inputs,
                    options: .init(authority: authority, subject: owner, timeoutSeconds: 30, parallelism: 2), assignments: bindings,
                    placementPins: [workers[0].workerID: firstPin, workers[1].workerID: secondPin], authority: authority
                )
                for worker in workers {
                    try journal.record(operation: operation, project: project, node: worker.workerID,
                                       outcome: .init(status: .executed, result: "succeeded"), authority: authority)
                }
                let saved = try XCTUnwrap(journal.load(project: project))
                func executePreview() throws -> (CLIRunResult, [String: Any]) {
                    let result = try CLIControlResultContract.result(from: CLIControlCommandExecutor.execute(prepared: prepared))
                    let body = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.standardOutput.utf8)) as? [String: Any], result.standardError)
                    return (result, try XCTUnwrap(body["wave"] as? [String: Any]))
                }
                let (planned, wave) = try executePreview()
                XCTAssertEqual(planned.exitCode, 0)
                let admitted = try XCTUnwrap(wave["workers"] as? [[String: Any]])
                XCTAssertEqual(admitted.map { $0["nodeUUID"] as? String }, [workers[0].workerID.uuidString])
                let replicas = try XCTUnwrap(admitted.first?["replicas"] as? [[String: Any]])
                XCTAssertEqual(replicas.first?["workerPlanSHA256"] as? String, workerPlan)
                XCTAssertEqual(replicas.first?["replacementResourceUUID"] as? String, replacement.uuidString)
                XCTAssertEqual((wave["held"] as? [[String: Any]])?.first?["reason"] as? String, "disruptionBudget")
                let firstWorker = workers[0].workerID
                let fact = try XCTUnwrap(observations.withLock { $0[firstWorker] })
                let priorResource = try XCTUnwrap(fact.resourceUUID)
                let binding = try XCTUnwrap(bindings[firstWorker])
                let approvedTarget = ClusterRollingUpdateApproval.Target(
                    placement: .init(serviceName: "web", replicaIndex: 0, nodeUUID: firstWorker, epoch: 1),
                    assignment: binding, serverSHA256: first.worker.certificateSHA256, workerPlanSHA256: workerPlan,
                    previousResourceUUID: priorResource, replacementResourceUUID: replacement
                )
                let approval = try ClusterRollingUpdateApproval(operation: saved, authority: authority,
                    desiredManifestSHA256: SHA256.hash(data: Data(canonicalDesired.utf8)).map { String(format: "%02x", $0) }.joined(),
                    subjectID: owner, operatorGeneration: 1, timeoutSeconds: 30, parallelism: 1, targets: [approvedTarget])
                let permit = ClusterDisruptionPermit(id: UUID(), operationUUID: operation, target: fact.target, assignment: binding)
                let dispatch = ClusterDisruptionDispatch(permit: permit, authorizedAtMilliseconds: fact.observedAtMilliseconds,
                    previousObservationSequence: fact.sequence, previousResourceUUID: priorResource, replacementResourceUUID: replacement)
                let waveActivation = ClusterDisruptionPermitRepository.AuthorizedWave(approval: approval, targets: [
                    .init(dispatch: dispatch, observation: fact)
                ], expiresAtMilliseconds: fact.observedAtMilliseconds + 30_000)
                let prepareRequest = try ClusterWorkerRollingUpdatePrepareRequest(
                    plan: .init(binding: binding, observation: fact, canonicalManifest: canonicalDesired),
                    authorization: .init(wave: waveActivation, dispatch: dispatch)
                )
                let rewritten = ClusterDependencyFact(clusterOperationUUID: fact.clusterOperationUUID, target: fact.target,
                    sequence: fact.sequence, state: .started, observedAtMilliseconds: fact.observedAtMilliseconds,
                    resourceUUID: fact.resourceUUID, restartVerified: nil)
                XCTAssertThrowsError(try ClusterWorkerRollingUpdatePrepareRequest(
                    plan: .init(binding: binding, observation: rewritten, canonicalManifest: canonicalDesired),
                    authorization: prepareRequest.authorization
                )) {
                    XCTAssertEqual($0 as? ClusterEnrolledLinkError, .invalidHandshake)
                }
                do {
                    _ = try await second.prepareRollingUpdate(prepareRequest, timeout: timeout, recorder: audit, subject: owner, authorize: {})
                    XCTFail("A wire preparation must name the authenticated worker.")
                } catch ClusterEnrolledLinkError.unauthorizedPeer {}
                XCTAssertEqual(preparations.withLock { $0 }, 0)
                let callerCurrent = Mutex(true)
                let auditHook = ClusterReadAuditHook(trail: audit) { event in
                    if ["cluster.rollout.prepare.prepared", "cluster.rollout.verifyUnopenedExpiry.held"].contains(event.reasonCode) {
                        callerCurrent.withLock { $0 = false }
                    }
                }
                let requireCaller: @Sendable () throws -> Void = {
                    guard callerCurrent.withLock({ $0 }) else { throw ClusterEnrolledLinkError.unauthorizedPeer }
                }
                do {
                    _ = try await first.prepareRollingUpdate(prepareRequest, timeout: timeout, recorder: auditHook,
                                                             subject: owner, authorize: requireCaller)
                    XCTFail("The control returned a preparation after its audit revoked the caller.")
                } catch ClusterEnrolledLinkError.unauthorizedPeer {}
                XCTAssertFalse(callerCurrent.withLock { $0 })
                let acknowledgment = try await first.prepareRollingUpdate(prepareRequest, timeout: timeout, recorder: audit, subject: owner, authorize: {})
                XCTAssertEqual(acknowledgment.planSHA256, workerPlan)
                let preparationRecords = try JSONDecoder().decode(AuditExportBundle.self, from: audit.exportVerified())
                    .records.map(\.record).filter { $0.reasonCode == "cluster.rollout.prepare.issued" }
                XCTAssertEqual(preparationRecords.count, 2)
                let preparationIDs = Set(preparationRecords.compactMap(\.requestID))
                XCTAssertEqual(preparationIDs.count, 2)
                XCTAssertFalse(preparationIDs.contains(prepareRequest.plan.requestUUID.uuidString.lowercased()))
                XCTAssertEqual(preparations.withLock { $0 }, 2)
                if verifyExpiry {
                    let expiry = try ClusterWorkerRollingUpdateExecuteRequest(prepareRequest.authorization, intent: .verifyUnopenedExpiry)
                    callerCurrent.withLock { $0 = true }
                    do {
                        _ = try await first.executeRollingUpdate(expiry, timeout: timeout, recorder: auditHook, subject: owner,
                                                                 authorizeReply: requireCaller, authorize: {})
                        XCTFail("The control returned an expiry reply after its audit revoked the caller.")
                    } catch ClusterEnrolledLinkError.unauthorizedPeer {}
                    XCTAssertFalse(callerCurrent.withLock { $0 })
                }
                let executeRequest = try ClusterWorkerRollingUpdateExecuteRequest(prepareRequest.authorization)
                do {
                    _ = try await second.executeRollingUpdate(executeRequest, timeout: timeout, recorder: audit, subject: owner,
                                                              authorizeReply: {}, authorize: {})
                    XCTFail("An unrelated worker cannot acknowledge rollout execution.")
                } catch ClusterEnrolledLinkError.unauthorizedPeer {}
                ageOfFirstWorker.withLock { $0 = 60_000 }
                let (blocked, staleWave) = try executePreview()
                XCTAssertNotEqual(blocked.exitCode, 0)
                XCTAssertEqual(staleWave["status"] as? String, "blocked")
                XCTAssertEqual((staleWave["workers"] as? [[String: Any]])?.count, 0)
                XCTAssertEqual(requests.withLock { $0 }, 4)
                XCTAssertEqual(workerPlans.withLock { $0 }, 1)
                ageOfFirstWorker.withLock { $0 = 0 }
                wrongPredecessor.withLock { $0 = true }
                let (wrongPlan, wrongWave) = try executePreview()
                XCTAssertNotEqual(wrongPlan.exitCode, 0)
                XCTAssertEqual((wrongWave["held"] as? [[String: Any]])?.last?["reason"] as? String, "workerPlanUnavailable")
                XCTAssertEqual(workerPlans.withLock { $0 }, 2)
                XCTAssertEqual(try journal.load(project: project), saved)

                let pendingPermit = UUID().uuidString.lowercased()
                try control.withValidatedConnection {
                    try $0.run("""
                        INSERT INTO cluster_disruption_permits
                            (permit_uuid, cluster_operation_uuid, placement_id, mode, reserved_at_ms)
                        VALUES (?, ?, ?, 'rollout', 1)
                        """, bindings: [.text(pendingPermit), .text(operation.uuidString.lowercased()),
                                        .text(placements.replicas[1].placementID(projectUUID: project))])
                }
                guard case .lifecycle(let options) = try CLICommand.parse(arguments: arguments) else {
                    return XCTFail("Expected the cluster update lifecycle command.")
                }
                do {
                    _ = try await lifecycle.run(options, text: desired, subject: owner, caller: .init(request: request, actor: actor))
                    XCTFail("An unsettled permit must hold the preview before collecting readiness.")
                } catch let diagnostic as HostwrightDiagnostic {
                    XCTAssertEqual(diagnostic.code, .daemonConflict)
                }
                XCTAssertEqual(requests.withLock { $0 }, 6)
                try control.withValidatedConnection {
                    try $0.run("DELETE FROM cluster_disruption_permits WHERE permit_uuid = ?",
                               bindings: [.text(pendingPermit)])
                }
                wrongPredecessor.withLock { $0 = false }
                detachSurvivor.withLock { $0 = true }
                do {
                    _ = try await lifecycle.run(options, text: desired, subject: owner, caller: .init(request: request, actor: actor))
                    XCTFail("A survivor disconnected while planning cannot count toward the wave.")
                } catch let diagnostic as HostwrightDiagnostic {
                    XCTAssertEqual(diagnostic.code, .daemonConflict)
                    XCTAssertTrue(diagnostic.message.contains("readiness or admission changed"))
                }
                XCTAssertEqual(try journal.load(project: project), saved)
                detachSurvivor.withLock { $0 = false }
                try await workers[1].withSession(workerStore: workerStores[1], planRollingUpdate: planUpdate(workers[1]),
                    prepareRollingUpdate: prepareUpdate(workers[1].workerID), executeRollingUpdate: executeUpdate(),
                    collectReadiness: observe(workers[1]), pressureProbe: RolloutPreviewPressure(), workerExecutionAudit: workerAudits[1]) { reconnected, timeout in
                    _ = try await register(workers[1], session: reconnected, timeout: timeout)
                    func confirm(_ digest: String, extraArguments: [String] = []) throws -> CLIRunResult {
                        let mutation = ["update", manifestPath.path, "--cluster", "--confirm-plan", digest, "--parallelism", "2", "--json"]
                        let route = try CLIControlRoute.classify(arguments: mutation + extraArguments)
                            .withAuthorizationScope(.init(projectIdentifier: project.uuidString.lowercased(), resourceIdentifier: nil))
                        let request = ControlRequestEnvelope(requestID: "confirm-update", operation: route.operation,
                            timeoutMilliseconds: 20_000, body: route.requestBody())
                        let authorized = commandEnvironment.authorizingClusterLifecycle(as: owner, caller: .init(request: request, actor: actor))
                        let prepared = try XCTUnwrap(CLIControlCommandExecutor.prepare(request: request, environment: authorized))
                        return try CLIControlResultContract.result(from: CLIControlCommandExecutor.execute(prepared: prepared))
                    }
                    if verifyExpiry {
                        _ = try executePreview()
                        let now = Date()
                        let sampled = observations.withLock { $0 }
                        let budget = try workers.map { worker in
                            let link = try XCTUnwrap(links.link(for: worker.workerID))
                            return ClusterDisruptionObservation(fact: try XCTUnwrap(sampled[worker.workerID]),
                                assignment: try XCTUnwrap(bindings[worker.workerID]), serverSHA256: link.target.serverSHA256,
                                receivedAtMilliseconds: Int64(now.timeIntervalSince1970 * 1_000))
                        }
                        // Give the authenticated expiry check its full seven-second RPC budget.
                        let expiryTimeoutSeconds = 8
                        let shortApproval = try ClusterRollingUpdateApproval(operation: saved, authority: authority,
                            desiredManifestSHA256: approval.desiredManifestSHA256, subjectID: owner, operatorGeneration: 1,
                            timeoutSeconds: expiryTimeoutSeconds, parallelism: 2, targets: [approvedTarget])
                        let digest = try shortApproval.sha256()
                        let repository = ClusterDisruptionPermitRepository(store: control)
                        _ = try repository.authorizeWave(approval: shortApproval, confirmation: digest, desiredManifest: canonicalDesired,
                            operation: saved, authority: authority, observations: budget, now: now)
                        try await Task.sleep(for: .seconds(expiryTimeoutSeconds) + .milliseconds(100))
                        func applyExpiredApproval() throws -> String? {
                            let result = try confirm(digest, extraArguments: ["--timeout", String(expiryTimeoutSeconds)])
                            XCTAssertEqual(result.exitCode, CLIExitCode.partialFailure.rawValue, result.standardError)
                            let body = try JSONSerialization.jsonObject(with: Data(result.standardOutput.utf8)) as? [String: Any]
                            return body?["status"] as? String
                        }
                        links.discard(try XCTUnwrap(links.link(for: firstWorker)))
                        XCTAssertEqual(try applyExpiredApproval(), "held")
                        XCTAssertEqual(try repository.unsettled(operation: saved, authority: authority, now: Date()).count, 1)
                        try await workers[0].withSession(
                            workerStore: workerStores[0], planRollingUpdate: planUpdate(workers[0]),
                            prepareRollingUpdate: prepareUpdate(firstWorker), executeRollingUpdate: executeUpdate(),
                            collectReadiness: observe(workers[0]), pressureProbe: RolloutPreviewPressure(), workerExecutionAudit: workerAudits[0]
                        ) { recovery, timeout in
                            _ = try await register(workers[0], session: recovery, timeout: timeout)
                            XCTAssertEqual(try applyExpiredApproval(), "held")
                            XCTAssertEqual(try repository.unsettled(operation: saved, authority: authority, now: Date()).count, 1)
                            withholdExpiryProof.withLock { $0 = false }
                            XCTAssertEqual(try applyExpiredApproval(), "expiredUnopened")
                        }
                        XCTAssertTrue(try repository.unsettled(operation: saved, authority: authority, now: Date()).isEmpty)
                        XCTAssertEqual(try repository.latestAbandonedApproval(operation: saved, authority: authority, now: Date()), digest)
                        XCTAssertTrue(executedNodes.withLock { $0.isEmpty })
                        XCTAssertTrue(try replacementEvents(control).isEmpty)
                        XCTAssertThrowsError(try repository.authorizeWave(approval: shortApproval, confirmation: digest, desiredManifest: canonicalDesired,
                            operation: saved, authority: authority, observations: budget, now: Date())) {
                            XCTAssertEqual($0 as? ClusterDisruptionPermitError, .stalePermit)
                        }
                    }
                    func verifyCompletedWaves() async throws {
                        // This fixture has no daemon heartbeat loop. Keep both workers current
                        // while exercising expiry, confirmation and replay on slow runners.
                        func refreshWorkers() async throws {
                            for worker in workers {
                                let link = try XCTUnwrap(links.link(for: worker.workerID))
                                _ = try await DaemonClusterHeartbeats.receiveHeartbeat(
                                    link, roster: roster, links: links, events: control.events, timeout: timeout)
                            }
                        }
                        for (index, worker) in workers.enumerated() {
                            try await refreshWorkers()
                            let (fresh, _) = try executePreview()
                            let report = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(fresh.standardOutput.utf8)) as? [String: Any])
                            let confirmation = try XCTUnwrap(report["confirmationPlanSHA256"] as? String)
                            for _ in 0..<2 {
                                try await refreshWorkers()
                                let applied = try confirm(confirmation)
                                guard applied.exitCode == 0 else {
                                    return XCTFail("Wave \(index + 1) failed: \(applied.standardError)")
                                }
                                let proof = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(applied.standardOutput.utf8)) as? [String: Any])
                                XCTAssertEqual(proof["status"] as? String, "completed")
                                XCTAssertEqual((proof["projectUUID"] as? String).flatMap(UUID.init(uuidString:)), project)
                                XCTAssertEqual((proof["baseOperationUUID"] as? String).flatMap(UUID.init(uuidString:)), operation)
                                XCTAssertEqual(proof["confirmationPlanSHA256"] as? String, confirmation)
                                XCTAssertEqual((proof["completedPlacementIDs"] as? [String])?.map { $0.lowercased() },
                                               [placements.replicas[index].placementID(projectUUID: project)])
                                XCTAssertEqual(proof["pendingPlacementIDs"] as? [String], [])
                            }
                            XCTAssertTrue(executedNodes.withLock { $0.contains(worker.workerID) })
                            XCTAssertEqual(executedNodes.withLock { $0.count }, index + 1)
                        }
                        try await refreshWorkers()
                        let (finished, finishedWave) = try executePreview()
                        XCTAssertEqual(finished.exitCode, 0, finished.standardOutput)
                        XCTAssertEqual(finishedWave["status"] as? String, "unchanged", finished.standardOutput)
                        XCTAssertTrue(try ClusterDisruptionPermitRepository(store: control).unsettled(
                            operation: saved, authority: authority, now: Date()).isEmpty)
                        let reopened = SQLiteStateStore(configuration: control.configuration)
                        let events = try replacementEvents(reopened)
                        XCTAssertEqual(events.map(\.clusterOperationUUID), [saved.operationUUID, saved.operationUUID])
                        XCTAssertEqual(Set(events.map(\.nodeUUID)), Set(workers.map(\.workerID)))
                        let completedPermits = try reopened.withValidatedConnection(readOnly: true) {
                            try $0.query("SELECT permit_uuid FROM cluster_disruption_permits WHERE completed_at_ms IS NOT NULL")
                                .compactMap { $0[0].flatMap(UUID.init(uuidString:)) }
                        }
                        XCTAssertEqual(Set(events.compactMap(\.rolloutPermitUUID)), Set(completedPermits))
                        func rolloutRecords(_ trail: TamperEvidentAuditTrail) throws -> [AuditRecord] {
                            let export = try trail.exportVerified()
                            XCTAssertEqual(try TamperEvidentAuditTrail.verifyExport(export).health, .healthy)
                            return try JSONDecoder().decode(AuditExportBundle.self, from: export).records.map(\.record)
                                .filter { $0.reasonCode.hasPrefix("cluster.rollout.") }
                        }
                        let controlRecords = try rolloutRecords(audit)
                        let workerRecords = try workerAudits.flatMap(rolloutRecords)
                        XCTAssertTrue(controlRecords.allSatisfy { $0.subjectID == owner })
                        XCTAssertEqual(Set(controlRecords.compactMap(\.operationRef)), [operation.uuidString.lowercased()])
                        let commands = ["plan", "prepare", "execute"] + (verifyExpiry ? ["verifyUnopenedExpiry", "resumeOpened"] : [])
                        for command in commands {
                            let issued = controlRecords.filter { $0.reasonCode == "cluster.rollout.\(command).issued" }
                            let accepted = workerRecords.filter { $0.reasonCode == "cluster.rollout.\(command).accepted" }
                            let issuedIDs = Set(issued.compactMap(\.requestID))
                            XCTAssertFalse(issuedIDs.isEmpty)
                            XCTAssertEqual(issuedIDs.count, issued.count)
                            XCTAssertEqual(issuedIDs, Set(accepted.compactMap(\.requestID)))
                            for start in issued {
                                let receipt = try XCTUnwrap(accepted.first { $0.requestID == start.requestID })
                                XCTAssertEqual(receipt.target, start.target)
                                XCTAssertEqual(receipt.operationRef, start.operationRef)
                                XCTAssertEqual(receipt.payloadDigest, start.payloadDigest)
                                XCTAssertEqual(receipt.planRef, start.planRef)
                                XCTAssertEqual(start.planRef, command == "plan" ? nil : "sha256:\(workerPlan)")
                            }
                        }
                        XCTAssertEqual(controlRecords.filter { $0.reasonCode == "cluster.rollout.execute.completed" }.count, 2)
                        XCTAssertTrue(controlRecords.contains { $0.reasonCode == "cluster.rollout.plan.unconfirmed" })
                        if verifyExpiry {
                            XCTAssertEqual(controlRecords.filter { $0.reasonCode == "cluster.rollout.verifyUnopenedExpiry.expiredUnopened" }.count, 1)
                        }
                    }
                    if verifyExpiry {
                        try await workers[0].withSession(
                            workerStore: workerStores[0], planRollingUpdate: planUpdate(workers[0]),
                            prepareRollingUpdate: prepareUpdate(workers[0].workerID), executeRollingUpdate: executeUpdate(),
                            collectReadiness: observe(workers[0]), pressureProbe: RolloutPreviewPressure(), workerExecutionAudit: workerAudits[0]
                        ) { refreshedFirst, timeout in
                            _ = try await register(workers[0], session: refreshedFirst, timeout: timeout)
                            try await workers[1].withSession(
                                workerStore: workerStores[1], planRollingUpdate: planUpdate(workers[1]),
                                prepareRollingUpdate: prepareUpdate(workers[1].workerID), executeRollingUpdate: executeUpdate(),
                                collectReadiness: observe(workers[1]), pressureProbe: RolloutPreviewPressure(), workerExecutionAudit: workerAudits[1]
                            ) { refreshedSecond, timeout in
                                _ = try await register(workers[1], session: refreshedSecond, timeout: timeout)
                                try await verifyCompletedWaves()
                            }
                        }
                    } else {
                        try await verifyCompletedWaves()
                    }
                }
            }
        }
    }

    private func replacementEvents(_ store: SQLiteStateStore) throws -> [ClusterEventPayload] {
        try store.events.loadAll().filter { $0.type == ClusterEventKind.assignmentReplicaReplaced.rawValue }
            .map { try XCTUnwrap(ClusterEventPayload.decode($0)) }
    }
}

private struct RolloutPreviewPressure: HostPressureProbe {
    func sample(at observationTime: Date) -> HostPressureSample { HostPressureSample(observedAt: observationTime) }
}

struct RolloutPlanningRuntime: RuntimeAdapter {
    let snapshot: RuntimeCapabilitySnapshot
    let inventorySnapshot: RuntimeInventory
    let digest: String

    init(container: RuntimeInventoryContainer, digest: Character = "b", supportsNativeProbes: Bool = false) throws {
        self.digest = "sha256:" + String(repeating: String(digest), count: 64)
        snapshot = .init(descriptor: .init(providerID: .appleContainerization, components: [
            .init(identifier: .appleContainerizationHelper, version: "1.1.0", build: "test", fingerprint: String(repeating: "a", count: 64)),
            .init(identifier: .containerizationHelperProtocolV1, version: "1",
                build: supportsNativeProbes ? ContainerizationHelperExecProbeRequest.protocolBuild : "test",
                fingerprint: String(repeating: "b", count: 64)),
            .init(identifier: .appleContainerizationFramework, version: "0.35.0", build: "test", fingerprint: String(repeating: "c", count: 64))
        ], minimumMacOSVersion: RuntimeProviderCapabilityContract.minimumMacOSVersion, supportedArchitectures: [.arm64]),
        host: .init(macOSVersion: .init(major: 26), macOSBuild: "25A1", architecture: .arm64),
        features: RuntimeProviderFeature.knownValues.map { .init(feature: $0, state: .available, reason: .implemented) })
        let machine = RuntimeInventoryMachine(state: .running, operatingSystem: "macOS 26", architecture: "arm64", runtimeVersion: "1.1.0", services: [])
        let unmarked = try RuntimeInventoryBuilder.build(machine: machine, containers: [container], images: [], networks: [], volumes: [])
        inventorySnapshot = try RuntimeInventoryBuilder.markRuntimeListAuthoritative(unmarked, source: .appleContainerizationRuntimeList)
    }

    func metadata() async -> RuntimeAdapterMetadata {
        .init(providerID: .appleContainerization, adapterName: "RolloutPlanningRuntime", adapterVersion: "1", runtimeName: "fixture",
              runtimeVersion: "1.1.0", supportsMutation: false, capabilities: [.readOnlyObservation])
    }
    func capabilities() async throws -> [RuntimeCapability] { [.readOnlyObservation] }
    func capabilitySnapshot() async throws -> RuntimeCapabilitySnapshot { snapshot }
    func inventory() async throws -> RuntimeInventory { inventorySnapshot }
    func localImageEvidence(for imageReference: String) async throws -> RuntimeLocalImageEvidence {
        .init(reference: imageReference, descriptorDigest: digest, variantDigest: digest, architecture: "arm64", operatingSystem: "linux")
    }
    func observe(desiredState: DesiredRuntimeState) async throws -> ObservedRuntimeState { throw unexpectedCall() }
    func plan(desiredState: DesiredRuntimeState, observedState: ObservedRuntimeState) async throws -> RuntimePlan { throw unexpectedCall() }
    func logs(for service: ObservedRuntimeService, tail: Int) async throws -> RuntimeLogResult { throw unexpectedCall() }
    func execute(_ action: PlannedRuntimeAction, confirmation: RuntimeMutationConfirmation?) async throws -> RuntimeEvent { throw unexpectedCall() }

    private func unexpectedCall() -> RuntimeAdapterError {
        XCTFail("Rolling update planning invoked an unrelated runtime operation.")
        return .capabilityUnavailable(.readOnlyObservation)
    }
}
