import CryptoKit
import Foundation
import HostwrightControlPlane
import HostwrightCore
import HostwrightManifest
import HostwrightNetworking
import HostwrightReconciler
import HostwrightRuntime
import HostwrightState
import XCTest
@testable import HostwrightCLI

final class ProjectDNSLifecycleCoordinatorTests: XCTestCase {
    func testCreatePersistsIntentBuildsExactInfrastructureAndIsIdempotent()
        async throws
    {
        let fixture = try makeDNSFixture()
        defer { fixture.cleanup() }

        let result = try await ProjectDNSLifecycleCoordinator.reconcile(
            preparation: fixture.preparation,
            planSHA256: dnsTestDigest("d"),
            store: fixture.store,
            helper: fixture.helper,
            runtime: fixture.runtime
        )

        let dnsID = dnsTestUUID(
            kind: "project-dns",
            fixture.preparation.projectResourceUUID
        )
        XCTAssertEqual(result.newlyCreatedDNSUUIDs, [dnsID])
        let record = try XCTUnwrap(
            try fixture.store.projectDNS.load(id: dnsID)
        )
        XCTAssertEqual(record.lifecycleState, .available)
        XCTAssertEqual(record.finalizerState, .active)
        XCTAssertNotNil(record.observedSHA256)
        XCTAssertNotNil(record.lastReadyRecordSHA256)
        XCTAssertEqual(
            try fixture.store.operationGroups.loadAll()
                .filter { $0.groupKind == "project-dns" }
                .map(\.status),
            [.succeeded]
        )
        let audit = await fixture.runtime.audit()
        XCTAssertEqual(audit.kinds, [.create, .start])
        XCTAssertEqual(audit.intentPersisted, [true, true])
        let service = try XCTUnwrap(audit.createdService)
        XCTAssertEqual(
            service.image,
            CoreDNSInfrastructureImage
                .immutableLinuxARM64Reference
        )
        XCTAssertEqual(service.ports, [])
        XCTAssertEqual(
            Set(service.networks.map(\.networkRuntimeIdentifier)),
            Set(
                fixture.preparation.desiredState.networks.map {
                    $0.identity.runtimeIdentifier
                }
            )
        )
        XCTAssertEqual(service.mounts.count, 1)
        XCTAssertEqual(service.mounts[0].access, .readOnly)
        XCTAssertEqual(service.mounts[0].target, "/etc/coredns")
        XCTAssertTrue(service.mounts[0].source.hasSuffix("/active"))
        XCTAssertEqual(
            service.command,
            ["-conf", "/etc/coredns/Corefile"]
        )
        XCTAssertTrue(
            RuntimeProjectDNSContract.isInfrastructure(
                service.labels
            )
        )

        let repeated = try await ProjectDNSLifecycleCoordinator
            .reconcile(
                preparation: fixture.preparation,
                planSHA256: dnsTestDigest("d"),
                store: fixture.store,
                helper: fixture.helper,
                runtime: fixture.runtime
        )
        XCTAssertEqual(repeated.newlyCreatedDNSUUIDs, [])
        let repeatedAudit = await fixture.runtime.audit()
        XCTAssertEqual(
            repeatedAudit.kinds,
            [.create, .start]
        )
    }

    func testNetworkPolicyIsAppliedObservedAndRemovedWithExactGeneration()
        async throws
    {
        let policy = HostwrightServiceNetworkPolicy(
            ingress: [
                HostwrightNetworkPolicyRule(
                    project: "dns-coordinator",
                    service: "api",
                    protocolName: .tcp,
                    port: 8_080
                ),
            ],
            egress: [
                HostwrightNetworkPolicyRule(
                    protocolName: .tcp,
                    port: 443,
                    dns: "updates.example.test"
                ),
            ]
        )
        let fixture = try makeDNSFixture(networkPolicy: policy)
        defer { fixture.cleanup() }

        _ = try await ProjectDNSLifecycleCoordinator.reconcile(
            preparation: fixture.preparation,
            planSHA256: dnsTestDigest("d"),
            store: fixture.store,
            helper: fixture.helper,
            runtime: fixture.runtime
        )

        let state = try XCTUnwrap(
            try fixture.store.projectDNS.list().first
        )
        let currentPlan = await fixture.helper.currentPolicyPlan()
        let currentObservation = await fixture.helper.snapshot()
        let plan = try XCTUnwrap(currentPlan)
        let observation = try XCTUnwrap(currentObservation)
        XCTAssertEqual(plan.generation, Int(state.generation))
        XCTAssertEqual(observation.policySHA256, plan.sha256)
        XCTAssertTrue(observation.policyActive)
        XCTAssertEqual(plan.services.map(\.serviceName), ["api"])
        XCTAssertEqual(
            plan.services.first?.ingressDefault,
            .deny
        )
        XCTAssertEqual(
            plan.services.first?.egressDefault,
            .deny
        )

        _ = try await ProjectDNSLifecycleCoordinator.reconcile(
            preparation: fixture.preparation,
            planSHA256: dnsTestDigest("d"),
            store: fixture.store,
            helper: fixture.helper,
            runtime: fixture.runtime
        )
        let applyCount = await fixture.helper.applyCount()
        XCTAssertEqual(applyCount, 1)

        try await ProjectDNSLifecycleCoordinator.remove(
            preparation: fixture.preparation,
            planSHA256: dnsTestDigest("e"),
            store: fixture.store,
            helper: fixture.helper,
            runtime: fixture.runtime
        )
        let removedPlan = await fixture.helper.currentPolicyPlan()
        XCTAssertNil(removedPlan)
    }

    func testPreMutationPrerequisitesRejectBeforeIntentOrEffects()
        async throws
    {
        let fixture = try makeDNSFixture(seedNetworks: false)
        defer { fixture.cleanup() }

        await XCTAssertThrowsErrorAsync {
            _ = try await ProjectDNSLifecycleCoordinator.reconcile(
                preparation: fixture.preparation,
                planSHA256: dnsTestDigest("d"),
                store: fixture.store,
                helper: fixture.helper,
                runtime: fixture.runtime
            )
        }
        XCTAssertTrue(
            try fixture.store.operationGroups.loadAll()
                .filter { $0.groupKind == "project-dns" }
                .isEmpty
        )
        let firstAudit = await fixture.runtime.audit()
        let firstApplyCount = await fixture.helper.applyCount()
        XCTAssertEqual(firstAudit.kinds, [])
        XCTAssertEqual(firstApplyCount, 0)

        let containerization = fixture.preparation.replacingProvider(
            .appleContainerization
        )
        await XCTAssertThrowsErrorAsync {
            _ = try await ProjectDNSLifecycleCoordinator.reconcile(
                preparation: containerization,
                planSHA256: dnsTestDigest("e"),
                store: fixture.store,
                helper: fixture.helper,
                runtime: fixture.runtime
            )
        }
        let secondAudit = await fixture.runtime.audit()
        XCTAssertEqual(secondAudit.kinds, [])
    }

    func testConflictingRuntimeOwnerQuarantinesWithoutMutation()
        async throws
    {
        let fixture = try makeDNSFixture()
        defer { fixture.cleanup() }
        await fixture.runtime.seedConflict(
            projectUUID: fixture.preparation.projectResourceUUID,
            projectName:
                fixture.preparation.desiredState.projectName
        )

        await XCTAssertThrowsErrorAsync {
            _ = try await ProjectDNSLifecycleCoordinator.reconcile(
                preparation: fixture.preparation,
                planSHA256: dnsTestDigest("d"),
                store: fixture.store,
                helper: fixture.helper,
                runtime: fixture.runtime
            )
        }

        let record = try XCTUnwrap(
            try fixture.store.projectDNS.load(
                id: dnsTestUUID(
                    kind: "project-dns",
                    fixture.preparation.projectResourceUUID
                )
            )
        )
        XCTAssertEqual(record.lifecycleState, .faulted)
        XCTAssertEqual(record.finalizerState, .quarantined)
        let conflictAudit = await fixture.runtime.audit()
        XCTAssertEqual(conflictAudit.kinds, [])
    }

    func testCompensatedCreateRetriesWithFreshFenceAfterLostObservation() async throws {
        let fixture = try makeDNSFixture()
        defer { fixture.cleanup() }
        // Plan and initial discovery succeed. Lose the first post-start observation.
        await fixture.runtime.failInventory(afterSuccessfulCalls: 2)
        func reconcile() async throws -> ProjectDNSLifecycleReconciliationResult {
            try await ProjectDNSLifecycleCoordinator.reconcile(
                preparation: fixture.preparation,
                planSHA256: dnsTestDigest("d"),
                store: fixture.store,
                helper: fixture.helper,
                runtime: fixture.runtime
            )
        }
        await XCTAssertThrowsErrorAsync { _ = try await reconcile() }
        let removed = await fixture.runtime.currentContainer()
        XCTAssertNil(removed)
        XCTAssertTrue(try fixture.store.projectDNS.list().isEmpty)
        let first = try XCTUnwrap(try fixture.store.operationGroups.loadAll().last)
        XCTAssertEqual(first.status, .failed)
        XCTAssertEqual(first.checkpoint, "create-compensated")
        let retry = try await reconcile()
        XCTAssertEqual(retry.newlyCreatedDNSUUIDs.count, 1)
        let available = try XCTUnwrap(try fixture.store.projectDNS.list().first)
        XCTAssertEqual(available.lifecycleState, .available)
        XCTAssertGreaterThan(available.generation, 3)
        XCTAssertNotEqual(available.fencingToken, first.fencingToken)
    }

    func testInterruptedAbsentCreateResumesFromPersistedIntent()
        async throws
    {
        let fixture = try makeDNSFixture(
            behavior: .failCreateOnce
        )
        defer { fixture.cleanup() }

        await XCTAssertThrowsErrorAsync {
            _ = try await ProjectDNSLifecycleCoordinator.reconcile(
                preparation: fixture.preparation,
                planSHA256: dnsTestDigest("d"),
                store: fixture.store,
                helper: fixture.helper,
                runtime: fixture.runtime
            )
        }
        let interrupted = try XCTUnwrap(
            try fixture.store.operationGroups.loadAll()
                .first { $0.groupKind == "project-dns" }
        )
        XCTAssertEqual(interrupted.status, .interrupted)

        let result = try await ProjectDNSLifecycleCoordinator.reconcile(
            preparation: fixture.preparation,
            planSHA256: dnsTestDigest("d"),
            store: fixture.store,
            helper: fixture.helper,
            runtime: fixture.runtime
        )
        XCTAssertEqual(result.newlyCreatedDNSUUIDs.count, 1)
        XCTAssertEqual(
            try fixture.store.projectDNS.list()
                .map(\.lifecycleState),
            [.available]
        )
        let recoveryAudit = await fixture.runtime.audit()
        XCTAssertEqual(
            recoveryAudit.kinds,
            [.create, .create, .start]
        )
    }

    func testRefreshRetainsPriorValidConfigurationOnApplyFailureThenCommits()
        async throws
    {
        let fixture = try makeDNSFixture()
        defer { fixture.cleanup() }
        _ = try await ProjectDNSLifecycleCoordinator.reconcile(
            preparation: fixture.preparation,
            planSHA256: dnsTestDigest("d"),
            store: fixture.store,
            helper: fixture.helper,
            runtime: fixture.runtime
        )
        let id = dnsTestUUID(
            kind: "project-dns",
            fixture.preparation.projectResourceUUID
        )
        let before = try XCTUnwrap(
            try fixture.store.projectDNS.load(id: id)
        )
        let helperBefore = await fixture.helper.snapshot()
        await fixture.helper.failNextApply()
        let observed = fixture.readyObservedState

        await XCTAssertThrowsErrorAsync {
            try await ProjectDNSLifecycleCoordinator.refresh(
                preparation: fixture.preparation,
                observedState: observed,
                planSHA256: dnsTestDigest("e"),
                store: fixture.store,
                helper: fixture.helper,
                runtime: fixture.runtime
            )
        }
        XCTAssertEqual(
            try fixture.store.projectDNS.load(id: id),
            before
        )
        let helperAfterFailure = await fixture.helper.snapshot()
        XCTAssertEqual(helperAfterFailure, helperBefore)

        try await ProjectDNSLifecycleCoordinator.refresh(
            preparation: fixture.preparation,
            observedState: observed,
            planSHA256: dnsTestDigest("f"),
            store: fixture.store,
            helper: fixture.helper,
            runtime: fixture.runtime
        )
        let refreshed = try XCTUnwrap(
            try fixture.store.projectDNS.load(id: id)
        )
        XCTAssertEqual(refreshed.generation, before.generation + 1)
        XCTAssertNotEqual(
            refreshed.lastReadyRecordSHA256,
            before.lastReadyRecordSHA256
        )
        XCTAssertNotEqual(
            refreshed.fencingToken,
            before.fencingToken
        )
        let predecessorFences =
            await fixture.helper.appliedPredecessorFencingTokens()
        XCTAssertEqual(
            predecessorFences,
            [nil, before.fencingToken, before.fencingToken]
        )
        let refreshAudit = await fixture.runtime.audit()
        XCTAssertEqual(refreshAudit.kinds, [.create, .start])
    }

    func testControlIngressBootstrapsRemoteOnlyRouteAndRefreshesExactReadyTargets() async throws {
        try await exerciseClusterIngressProjection(onControl: true)
    }

    func testWorkerIngressBootstrapsRemoteOnlyRouteAndRefreshesExactReadyTargets() async throws {
        try await exerciseClusterIngressProjection(onControl: false)
    }

    private func exerciseClusterIngressProjection(onControl: Bool) async throws {
        let fixture = try makeDNSFixture(ingress: true, ingressService: "remote")
        defer { fixture.cleanup() }
        let project = try XCTUnwrap(UUID(uuidString: fixture.preparation.projectResourceUUID))
        let source = UUID(), worker = UUID(), unavailable = UUID()
        let control = onControl ? source : unavailable
        let readyReplica = ClusterReplicaPlacement(serviceName: "remote", replicaIndex: 0, nodeUUID: worker, epoch: 1)
        let placement = ClusterPlacementMap(projectUUID: project, replicas: [
            .init(serviceName: "api", replicaIndex: 0, nodeUUID: source, epoch: 1),
            readyReplica, .init(serviceName: "remote", replicaIndex: 1, nodeUUID: unavailable, epoch: 1),
        ])
        let requested = HostwrightResourceSet(cpus: 1, memory: "256MiB")
        let resources = HostwrightResources(requests: requested, limits: requested)
        var remote = HostwrightService(name: "remote", image: "local/remote:latest", replicas: 2, resources: resources,
            publishedPorts: [.init(target: .init(start: 8080, end: 8080))])
        remote.networks = [.init(network: "application")]
        let manifest = HostwrightManifest(
            version: 3, project: "dns-coordinator", imagePolicy: nil, imageTrust: nil, imageSBOM: nil,
            networks: ["application": .init(name: "application")], certificates: [:], ingress: fixture.preparation.ingress,
            services: [.init(name: "api", image: "local/api:latest", resources: resources), remote]
        )
        let inputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: ManifestCanonicalEncoder.encode(manifest),
            canonicalPlacementMapJSON: String(decoding: ControlPlaneCanonicalJSON.encode(placement), as: UTF8.self))
        let offer = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: project, generation: 1,
            fencingToken: UUID(), inputs: inputs)
        let binding = try offer.confirmed(nodePlanSHA256: dnsTestDigest("d"))
        let assignment = ClusterAcceptedAssignment(binding: binding, inputs: inputs, nodeUUID: source,
            controlNodeUUID: control, clusterOperationUUID: UUID())
        let holding = try XCTUnwrap(ClusterIngressTargets.holding(command: .up, assignment: assignment))
        XCTAssertNil(try ClusterIngressTargets.holding(command: .down, assignment: nil))
        XCTAssertNil(try ClusterIngressTargets.holding(command: .remove, assignment: assignment))
        let readyID = try XCTUnwrap(UUID(uuidString: readyReplica.placementID(projectUUID: project)))
        let ready = try ClusterIngressTargets(assignment: assignment, ready: [readyID, UUID()])
        XCTAssertNil(ready.target(service: "remote", port: 8081))

        _ = try await ProjectDNSLifecycleCoordinator.reconcile(
            preparation: fixture.preparation, planSHA256: binding.nodePlanSHA256, store: fixture.store, helper: fixture.helper,
            runtime: fixture.runtime, ingressTargets: holding
        )
        let initialBindings = await fixture.helper.currentIngressBindings()
        let initialRoute = try XCTUnwrap(initialBindings.first?.routes.first)
        XCTAssertEqual(initialRoute.clusterTarget?.assignmentUUID, binding.assignmentUUID)
        XCTAssertEqual(initialRoute.clusterTarget?.nodeUUIDs, [])
        XCTAssertTrue(initialRoute.backends.isEmpty)
        let before = try XCTUnwrap(fixture.store.projectDNS.list().first)

        enum Stale: Error { case readiness }
        await XCTAssertThrowsErrorAsync {
            try await ProjectDNSLifecycleCoordinator.refresh(
                preparation: fixture.preparation, observedState: fixture.readyObservedState, planSHA256: binding.nodePlanSHA256,
                store: fixture.store, helper: fixture.helper, runtime: fixture.runtime, ingressTargets: ready,
                authorize: { throw Stale.readiness }
            )
        }
        XCTAssertEqual(try fixture.store.projectDNS.list(), [before])
        let nextOffer = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: project, generation: 2,
            fencingToken: UUID(), inputs: inputs)
        let next = try nextOffer.confirmed(nodePlanSHA256: dnsTestDigest("e"))
        let successor = ClusterAcceptedAssignment(binding: next, inputs: inputs, nodeUUID: source,
            controlNodeUUID: control, clusterOperationUUID: UUID())
        let down = try XCTUnwrap(ClusterIngressTargets.holding(command: .down, assignment: successor))
        for command in [LifecycleCommand.start, .stop] {
            let targets = try XCTUnwrap(ClusterIngressTargets.holding(command: command, assignment: successor))
            XCTAssertEqual(targets.target(service: "remote", port: 8080)?.nodeUUIDs, [])
        }
        await XCTAssertThrowsErrorAsync {
            try await ProjectDNSLifecycleCoordinator.refresh(
                preparation: fixture.preparation, observedState: fixture.readyObservedState, planSHA256: next.nodePlanSHA256,
                store: fixture.store, helper: fixture.helper, runtime: fixture.runtime, ingressTargets: nil
            )
        }
        for (projection, nodes, expected) in [(ready, [worker], binding), (down, [], next)] {
            try await ProjectDNSLifecycleCoordinator.refresh(
                preparation: fixture.preparation, observedState: fixture.readyObservedState, planSHA256: expected.nodePlanSHA256,
                store: fixture.store, helper: fixture.helper, runtime: fixture.runtime, ingressTargets: projection
            )
            let bindings = await fixture.helper.currentIngressBindings()
            let route = try XCTUnwrap(bindings.first?.routes.first)
            XCTAssertEqual(route.clusterTarget?.nodeUUIDs, nodes)
            XCTAssertEqual(route.clusterTarget?.projectUUID, project)
            XCTAssertEqual(route.clusterTarget?.assignmentUUID, expected.assignmentUUID)
            XCTAssertTrue(route.backends.isEmpty)
        }
        let after = try XCTUnwrap(fixture.store.projectDNS.list().first)
        XCTAssertEqual(after.id, before.id)
        XCTAssertEqual(after.generation, before.generation + 2)
        let audit = await fixture.runtime.audit()
        XCTAssertEqual(audit.kinds, [.create, .start])
    }

    func testGatewayRefreshOwnsAndWithdrawsItsPortWithoutReplacingDNS() async throws {
        let fixture = try makeDNSFixture()
        defer { fixture.cleanup() }
        _ = try await ProjectDNSLifecycleCoordinator.reconcile(
            preparation: fixture.preparation, planSHA256: dnsTestDigest("d"),
            store: fixture.store, helper: fixture.helper, runtime: fixture.runtime
        )
        let before = try XCTUnwrap(fixture.store.projectDNS.list().first)
        let project = try XCTUnwrap(UUID(uuidString: fixture.preparation.projectResourceUUID))
        let binding = ProjectDNSHostAccessBinding(
            clusterTarget: .init(projectUUID: project, assignmentUUID: UUID(), serviceName: "api", nodeUUIDs: [UUID()]),
            listenAddress: "192.168.70.1", clientCIDR: "192.168.70.0/24", port: 8080
        )
        enum StaleReadiness: Error { case changed }
        await XCTAssertThrowsErrorAsync {
            try await ProjectDNSLifecycleCoordinator.refresh(
                preparation: fixture.preparation, observedState: fixture.readyObservedState, planSHA256: dnsTestDigest("e"),
                store: fixture.store, helper: fixture.helper, runtime: fixture.runtime, gatewayBindings: [binding],
                authorize: { throw StaleReadiness.changed }
            )
        }
        XCTAssertEqual(try fixture.store.projectDNS.list(), [before])
        XCTAssertTrue(try fixture.store.networkPorts.loadProject(projectUUID: project.uuidString.lowercased()).isEmpty)

        try await ProjectDNSLifecycleCoordinator.refresh(
            preparation: fixture.preparation, observedState: fixture.readyObservedState, planSHA256: dnsTestDigest("e"),
            store: fixture.store, helper: fixture.helper, runtime: fixture.runtime, gatewayBindings: [binding]
        )
        let serving = try XCTUnwrap(fixture.store.projectDNS.list().first)
        let active = try XCTUnwrap(fixture.store.networkPorts.loadProject(projectUUID: project.uuidString.lowercased()).first)
        XCTAssertEqual(serving.generation, before.generation + 1)
        XCTAssertEqual(active.resourceUUID, serving.id)
        XCTAssertEqual(active.fencingToken, serving.fencingToken)
        XCTAssertEqual(active.bindAddress, binding.listenAddress)
        XCTAssertEqual(active.hostPort, binding.port)
        XCTAssertEqual(active.lifecycleState, .active)
        let helper = await fixture.helper.snapshot()
        XCTAssertEqual(helper?.hostAccessSHA256, active.observedSHA256)

        try await ProjectDNSLifecycleCoordinator.refresh(
            preparation: fixture.preparation, observedState: fixture.readyObservedState, planSHA256: dnsTestDigest("f"),
            store: fixture.store, helper: fixture.helper, runtime: fixture.runtime
        )
        let withdrawn = try XCTUnwrap(fixture.store.projectDNS.list().first)
        XCTAssertEqual(withdrawn.generation, serving.generation + 1)
        XCTAssertNotEqual(withdrawn.lastReadyRecordSHA256, serving.lastReadyRecordSHA256)
        XCTAssertEqual(try fixture.store.networkPorts.load(id: active.id)?.lifecycleState, .released)
        let audit = await fixture.runtime.audit()
        XCTAssertEqual(audit.kinds, [.create, .start])
    }

    func testWithdrawalSupersedesInterruptedGatewayPublicationEvenWhenStoredReadinessMatches() async throws {
        let fixture = try makeDNSFixture()
        defer { fixture.cleanup() }
        _ = try await ProjectDNSLifecycleCoordinator.reconcile(
            preparation: fixture.preparation, planSHA256: dnsTestDigest("d"),
            store: fixture.store, helper: fixture.helper, runtime: fixture.runtime)
        let project = try XCTUnwrap(UUID(uuidString: fixture.preparation.projectResourceUUID))
        let binding = ProjectDNSHostAccessBinding(
            clusterTarget: .init(projectUUID: project, assignmentUUID: UUID(), serviceName: "api", nodeUUIDs: [UUID()]),
            listenAddress: "192.168.70.1", clientCIDR: "192.168.70.0/24", port: 8080)
        func refresh(_ hash: String, _ bindings: [ProjectDNSHostAccessBinding]) async throws {
            try await ProjectDNSLifecycleCoordinator.refresh(
                preparation: fixture.preparation, observedState: fixture.readyObservedState,
                planSHA256: hash, store: fixture.store, helper: fixture.helper,
                runtime: fixture.runtime, gatewayBindings: bindings)
        }
        try await refresh(dnsTestDigest("a"), [])
        let before = try XCTUnwrap(fixture.store.projectDNS.list().first)
        // Two plans can leave receipts for the same generation. Only the
        // helper's exact active fence identifies the one actually published.
        await fixture.helper.failNextApply()
        await XCTAssertThrowsErrorAsync { try await refresh(dnsTestDigest("b"), [binding]) }
        await fixture.runtime.failInventory(afterSuccessfulCalls: 2)
        await XCTAssertThrowsErrorAsync { try await refresh(dnsTestDigest("e"), [binding]) }
        let active = await fixture.helper.activeIdentity()
        let published = try XCTUnwrap(active)
        XCTAssertEqual(published.generation, before.generation + 1)
        XCTAssertEqual(try fixture.store.projectDNS.list(), [before])

        let reserved = try XCTUnwrap(fixture.store.networkPorts.loadProject(projectUUID: before.projectUUID).first)
        XCTAssertEqual(reserved.fencingToken, published.fencingToken)
        await fixture.helper.replaceFence(UUID().uuidString.lowercased())
        await XCTAssertThrowsErrorAsync { try await refresh(dnsTestDigest("f"), []) }
        XCTAssertEqual(try fixture.store.projectDNS.list(), [before])
        await fixture.helper.replaceFence(published.fencingToken)
        try await refresh(dnsTestDigest("f"), [])
        let after = try XCTUnwrap(fixture.store.projectDNS.list().first)
        XCTAssertEqual(after.generation, published.generation + 1)
        XCTAssertEqual(after.desiredSHA256, before.desiredSHA256)
        XCTAssertEqual(after.lastReadyRecordSHA256, before.lastReadyRecordSHA256)
        let finalIdentity = await fixture.helper.activeIdentity()
        XCTAssertEqual(finalIdentity?.fencingToken, after.fencingToken)
        let predecessors = await fixture.helper.appliedPredecessorFencingTokens()
        XCTAssertEqual(predecessors.last ?? nil, published.fencingToken)
        let released = try XCTUnwrap(fixture.store.networkPorts.load(id: reserved.id))
        XCTAssertEqual(released.lifecycleState, .released)
        XCTAssertTrue(try fixture.store.networkPorts.loadProject(projectUUID: before.projectUUID).isEmpty)
        try await refresh(dnsTestDigest("f"), [])
        XCTAssertEqual(try fixture.store.projectDNS.list(), [after])
    }

    func testSecondInterruptedRefreshReplaysItsOwnFenceAcrossUncommittedPredecessor() async throws {
        let fixture = try makeDNSFixture()
        defer { fixture.cleanup() }
        _ = try await ProjectDNSLifecycleCoordinator.reconcile(
            preparation: fixture.preparation, planSHA256: dnsTestDigest("d"),
            store: fixture.store, helper: fixture.helper, runtime: fixture.runtime)
        let before = try XCTUnwrap(fixture.store.projectDNS.list().first)
        func refresh(_ hash: String) async throws {
            try await ProjectDNSLifecycleCoordinator.refresh(
                preparation: fixture.preparation, observedState: fixture.readyObservedState,
                planSHA256: hash, store: fixture.store, helper: fixture.helper, runtime: fixture.runtime)
        }
        for hash in [dnsTestDigest("a"), dnsTestDigest("b")] {
            await fixture.runtime.failInventory(afterSuccessfulCalls: 2)
            await XCTAssertThrowsErrorAsync { try await refresh(hash) }
            XCTAssertEqual(try fixture.store.projectDNS.list(), [before])
        }
        let active = await fixture.helper.activeIdentity()
        let published = try XCTUnwrap(active)
        XCTAssertEqual(published.generation, before.generation + 2)
        try await refresh(dnsTestDigest("b"))
        let final = try XCTUnwrap(fixture.store.projectDNS.list().first)
        XCTAssertEqual(final.generation, published.generation)
        XCTAssertEqual(final.fencingToken, published.fencingToken)
    }

    func testInterruptedRefreshAfterHelperApplyResumesWithoutFenceMismatch()
        async throws
    {
        let fixture = try makeDNSFixture()
        defer { fixture.cleanup() }
        _ = try await ProjectDNSLifecycleCoordinator.reconcile(
            preparation: fixture.preparation,
            planSHA256: dnsTestDigest("d"),
            store: fixture.store,
            helper: fixture.helper,
            runtime: fixture.runtime
        )
        let id = dnsTestUUID(
            kind: "project-dns",
            fixture.preparation.projectResourceUUID
        )
        let before = try XCTUnwrap(
            try fixture.store.projectDNS.load(id: id)
        )
        await fixture.runtime.failInventory(
            afterSuccessfulCalls: 2
        )

        await XCTAssertThrowsErrorAsync {
            try await ProjectDNSLifecycleCoordinator.refresh(
                preparation: fixture.preparation,
                observedState: fixture.readyObservedState,
                planSHA256: dnsTestDigest("e"),
                store: fixture.store,
                helper: fixture.helper,
                runtime: fixture.runtime
            )
        }
        let interrupted = try XCTUnwrap(
            try fixture.store.operationGroups.loadAll()
                .first {
                    $0.groupKind == "project-dns" &&
                        $0.plannedActionType == "refresh"
                }
        )
        XCTAssertEqual(interrupted.status, .interrupted)
        XCTAssertEqual(
            try fixture.store.projectDNS.load(id: id),
            before
        )
        let interruptedHelperIdentity =
            await fixture.helper.activeIdentity()
        let interruptedHelper = try XCTUnwrap(
            interruptedHelperIdentity
        )
        XCTAssertEqual(
            interruptedHelper.generation,
            before.generation + 1
        )
        XCTAssertEqual(
            interruptedHelper.fencingToken,
            interrupted.fencingToken
        )

        try await ProjectDNSLifecycleCoordinator.refresh(
            preparation: fixture.preparation,
            observedState: fixture.readyObservedState,
            planSHA256: dnsTestDigest("e"),
            store: fixture.store,
            helper: fixture.helper,
            runtime: fixture.runtime
        )

        let refreshed = try XCTUnwrap(
            try fixture.store.projectDNS.load(id: id)
        )
        let activeHelperIdentity =
            await fixture.helper.activeIdentity()
        let helperIdentity = try XCTUnwrap(activeHelperIdentity)
        XCTAssertEqual(refreshed.generation, before.generation + 1)
        XCTAssertEqual(refreshed.operationGroupID, interrupted.id)
        XCTAssertEqual(helperIdentity.generation, refreshed.generation)
        XCTAssertEqual(
            helperIdentity.fencingToken,
            refreshed.fencingToken
        )
        XCTAssertEqual(
            try fixture.store.operationGroups.load(
                id: interrupted.id
            )?.status,
            .succeeded
        )
    }

    func testRemovalLosingAuthorityAfterDNSIntentDoesNotStopRuntimeUntilAuthorizedReplay() async throws {
        let fixture = try makeDNSFixture()
        defer { fixture.cleanup() }
        let store = fixture.store
        _ = try await ProjectDNSLifecycleCoordinator.reconcile(
            preparation: fixture.preparation, planSHA256: dnsTestDigest("d"),
            store: store, helper: fixture.helper, runtime: fixture.runtime
        )
        func remove() async throws {
            try await ProjectDNSLifecycleCoordinator.remove(
                preparation: fixture.preparation, planSHA256: dnsTestDigest("e"),
                store: store, helper: fixture.helper, runtime: fixture.runtime
            )
        }
        do {
            try await RuntimeActivationAuthority.$validator.withValue({
                if try store.projectDNS.list().first?.lifecycleState == .deleting {
                    throw ClusterAssignmentStateError.staleAssignment
                }
            }) {
                try await remove()
            }
            XCTFail("A stale assignment must not stop project DNS.")
        } catch is RuntimeActivationAuthorityRejection {}
        let held = await fixture.runtime.audit()
        XCTAssertEqual(held.kinds, [.create, .start])
        let active = await fixture.helper.snapshot()
        XCTAssertNotNil(active)
        try await remove()
        let finished = await fixture.runtime.audit()
        XCTAssertEqual(finished.kinds, [.create, .start, .stop, .remove])
        XCTAssertTrue(try store.projectDNS.list().isEmpty)
    }

    func testRemoveDeletesExactRuntimeAndHelperBeforeState()
        async throws
    {
        let fixture = try makeDNSFixture()
        defer { fixture.cleanup() }
        _ = try await ProjectDNSLifecycleCoordinator.reconcile(
            preparation: fixture.preparation,
            planSHA256: dnsTestDigest("d"),
            store: fixture.store,
            helper: fixture.helper,
            runtime: fixture.runtime
        )

        try await ProjectDNSLifecycleCoordinator.remove(
            preparation: fixture.preparation,
            planSHA256: dnsTestDigest("e"),
            store: fixture.store,
            helper: fixture.helper,
            runtime: fixture.runtime
        )

        XCTAssertTrue(try fixture.store.projectDNS.list().isEmpty)
        let removedContainer = await fixture.runtime.currentContainer()
        let removedHelper = await fixture.helper.snapshot()
        let removeAudit = await fixture.runtime.audit()
        XCTAssertNil(removedContainer)
        XCTAssertNil(removedHelper)
        XCTAssertEqual(
            removeAudit.kinds,
            [.create, .start, .stop, .remove]
        )
    }

    func testCommittedDeleteAllowsMonotonicRecreateWithoutReplayingCreate()
        async throws
    {
        let fixture = try makeDNSFixture()
        defer { fixture.cleanup() }
        _ = try await ProjectDNSLifecycleCoordinator.reconcile(
            preparation: fixture.preparation,
            planSHA256: dnsTestDigest("d"),
            store: fixture.store,
            helper: fixture.helper,
            runtime: fixture.runtime
        )
        let dnsID = dnsTestUUID(
            kind: "project-dns",
            fixture.preparation.projectResourceUUID
        )
        let first = try XCTUnwrap(
            try fixture.store.projectDNS.load(id: dnsID)
        )
        let firstHelperObservation =
            await fixture.helper.activeIdentity()
        let firstHelper = try XCTUnwrap(firstHelperObservation)
        let firstRuntimeObservation =
            await fixture.runtime.currentContainer()
        let firstRuntime = try XCTUnwrap(firstRuntimeObservation)
        XCTAssertEqual(firstHelper.generation, first.generation)
        XCTAssertEqual(
            firstRuntime.ownership.map {
                Int64($0.resourceGeneration)
            },
            first.generation
        )

        try await ProjectDNSLifecycleCoordinator.remove(
            preparation: fixture.preparation,
            planSHA256: dnsTestDigest("e"),
            store: fixture.store,
            helper: fixture.helper,
            runtime: fixture.runtime
        )
        XCTAssertNil(try fixture.store.projectDNS.load(id: dnsID))

        let recreated = try await ProjectDNSLifecycleCoordinator
            .reconcile(
                preparation: fixture.preparation,
                planSHA256: dnsTestDigest("d"),
                store: fixture.store,
                helper: fixture.helper,
                runtime: fixture.runtime
            )

        XCTAssertEqual(recreated.newlyCreatedDNSUUIDs, [dnsID])
        let second = try XCTUnwrap(
            try fixture.store.projectDNS.load(id: dnsID)
        )
        let secondHelperObservation =
            await fixture.helper.activeIdentity()
        let secondHelper = try XCTUnwrap(secondHelperObservation)
        let secondRuntimeObservation =
            await fixture.runtime.currentContainer()
        let secondRuntime = try XCTUnwrap(secondRuntimeObservation)
        XCTAssertGreaterThan(second.generation, first.generation)
        XCTAssertNotEqual(second.fencingToken, first.fencingToken)
        XCTAssertEqual(secondHelper.generation, second.generation)
        XCTAssertEqual(
            secondHelper.fencingToken,
            second.fencingToken
        )
        XCTAssertEqual(
            secondRuntime.ownership.map {
                Int64($0.resourceGeneration)
            },
            second.generation
        )
        XCTAssertEqual(
            secondRuntime.ownership?.fencingToken,
            second.fencingToken
        )
        let audit = await fixture.runtime.audit()
        XCTAssertEqual(
            audit.kinds,
            [.create, .start, .stop, .remove, .create, .start]
        )
        let createGroups = try fixture.store.operationGroups.loadAll()
            .filter {
                $0.groupKind == "project-dns" &&
                    $0.plannedActionType == "create"
            }
        XCTAssertEqual(createGroups.count, 2)
        XCTAssertEqual(Set(createGroups.map(\.id)).count, 2)
        XCTAssertTrue(
            createGroups.allSatisfy { $0.status == .succeeded }
        )
    }

    func testInterruptedStopEffectResumesWithDeleteWithoutDuplicateStop()
        async throws
    {
        let fixture = try makeDNSFixture(
            behavior: .failStopAfterEffectOnce
        )
        defer { fixture.cleanup() }
        _ = try await ProjectDNSLifecycleCoordinator.reconcile(
            preparation: fixture.preparation,
            planSHA256: dnsTestDigest("d"),
            store: fixture.store,
            helper: fixture.helper,
            runtime: fixture.runtime
        )
        let available = try XCTUnwrap(
            try fixture.store.projectDNS.list().first
        )

        await XCTAssertThrowsErrorAsync {
            try await ProjectDNSLifecycleCoordinator.remove(
                preparation: fixture.preparation,
                planSHA256: dnsTestDigest("e"),
                store: fixture.store,
                helper: fixture.helper,
                runtime: fixture.runtime
            )
        }
        let interrupted = try XCTUnwrap(
            try fixture.store.projectDNS.list().first
        )
        XCTAssertEqual(interrupted.lifecycleState, .deleting)
        XCTAssertEqual(interrupted.finalizerState, .releasing)
        let stoppedContainer =
            await fixture.runtime.currentContainer()
        let interruptedAudit =
            await fixture.runtime.audit()
        XCTAssertEqual(
            stoppedContainer?.lifecycle,
            .exited
        )
        XCTAssertEqual(
            Set(stoppedContainer?.networks.map(\.networkID) ?? []),
            Set(
                fixture.preparation.desiredState.networks.map {
                    $0.identity.runtimeIdentifier
                }
            )
        )
        XCTAssertTrue(
            stoppedContainer?.networks.allSatisfy {
                $0.addresses.isEmpty
            } ?? false
        )
        XCTAssertNotEqual(
            interrupted.fencingToken,
            available.fencingToken
        )
        XCTAssertEqual(
            stoppedContainer?.ownership?.fencingToken,
            available.fencingToken
        )
        XCTAssertNotEqual(
            stoppedContainer?.ownership?.fencingToken,
            interrupted.fencingToken
        )
        XCTAssertEqual(
            interruptedAudit.kinds,
            [.create, .start, .stop]
        )

        try await ProjectDNSLifecycleCoordinator.remove(
            preparation: fixture.preparation,
            planSHA256: dnsTestDigest("e"),
            store: fixture.store,
            helper: fixture.helper,
            runtime: fixture.runtime
        )

        XCTAssertTrue(try fixture.store.projectDNS.list().isEmpty)
        let removedContainer =
            await fixture.runtime.currentContainer()
        let removedHelper =
            await fixture.helper.snapshot()
        let completedAudit =
            await fixture.runtime.audit()
        XCTAssertNil(removedContainer)
        XCTAssertNil(removedHelper)
        XCTAssertEqual(
            completedAudit.kinds,
            [.create, .start, .stop, .remove]
        )
    }

    func testDeleteAfterRefreshResumesWithDistinctRuntimeAndHelperAuthority()
        async throws
    {
        let fixture = try makeDNSFixture(
            behavior: .failStopAfterEffectOnce
        )
        defer { fixture.cleanup() }
        _ = try await ProjectDNSLifecycleCoordinator.reconcile(
            preparation: fixture.preparation,
            planSHA256: dnsTestDigest("d"),
            store: fixture.store,
            helper: fixture.helper,
            runtime: fixture.runtime
        )
        let created = try XCTUnwrap(
            try fixture.store.projectDNS.list().first
        )
        try await ProjectDNSLifecycleCoordinator.refresh(
            preparation: fixture.preparation,
            observedState: fixture.readyObservedState,
            planSHA256: dnsTestDigest("e"),
            store: fixture.store,
            helper: fixture.helper,
            runtime: fixture.runtime
        )
        let refreshed = try XCTUnwrap(
            try fixture.store.projectDNS.list().first
        )
        let runtimeBeforeDelete =
            await fixture.runtime.currentContainer()
        let runtimeOwnership = try XCTUnwrap(
            runtimeBeforeDelete?.ownership
        )
        XCTAssertGreaterThan(refreshed.generation, created.generation)
        XCTAssertNotEqual(
            refreshed.fencingToken,
            runtimeOwnership.fencingToken
        )
        XCTAssertLessThan(
            Int64(runtimeOwnership.resourceGeneration),
            refreshed.generation
        )

        await XCTAssertThrowsErrorAsync {
            try await ProjectDNSLifecycleCoordinator.remove(
                preparation: fixture.preparation,
                planSHA256: dnsTestDigest("f"),
                store: fixture.store,
                helper: fixture.helper,
                runtime: fixture.runtime
            )
        }
        try await ProjectDNSLifecycleCoordinator.remove(
            preparation: fixture.preparation,
            planSHA256: dnsTestDigest("f"),
            store: fixture.store,
            helper: fixture.helper,
            runtime: fixture.runtime
        )

        XCTAssertTrue(try fixture.store.projectDNS.list().isEmpty)
        let finalRuntime = await fixture.runtime.currentContainer()
        let finalHelper = await fixture.helper.activeIdentity()
        XCTAssertNil(finalRuntime)
        XCTAssertNil(finalHelper)
        let audit = await fixture.runtime.audit()
        XCTAssertEqual(
            audit.kinds,
            [.create, .start, .stop, .remove]
        )
    }

    func testInterruptedRemoveAfterRuntimeDeletionResumesExactDeletion()
        async throws
    {
        let fixture = try makeDNSFixture()
        defer { fixture.cleanup() }
        _ = try await ProjectDNSLifecycleCoordinator.reconcile(
            preparation: fixture.preparation,
            planSHA256: dnsTestDigest("d"),
            store: fixture.store,
            helper: fixture.helper,
            runtime: fixture.runtime
        )
        await fixture.helper.failNextRemove()

        await XCTAssertThrowsErrorAsync {
            try await ProjectDNSLifecycleCoordinator.remove(
                preparation: fixture.preparation,
                planSHA256: dnsTestDigest("e"),
                store: fixture.store,
                helper: fixture.helper,
                runtime: fixture.runtime
            )
        }
        let deleting = try XCTUnwrap(
            try fixture.store.projectDNS.list().first
        )
        XCTAssertEqual(deleting.lifecycleState, .deleting)
        XCTAssertEqual(deleting.finalizerState, .releasing)
        let interruptedContainer =
            await fixture.runtime.currentContainer()
        let retainedHelper = await fixture.helper.snapshot()
        XCTAssertNil(interruptedContainer)
        XCTAssertNotNil(retainedHelper)
        XCTAssertEqual(
            try fixture.store.operationGroups.load(
                id: deleting.operationGroupID
            )?.status,
            .interrupted
        )

        try await ProjectDNSLifecycleCoordinator.remove(
            preparation: fixture.preparation,
            planSHA256: dnsTestDigest("e"),
            store: fixture.store,
            helper: fixture.helper,
            runtime: fixture.runtime
        )

        XCTAssertTrue(try fixture.store.projectDNS.list().isEmpty)
        let removedHelper = await fixture.helper.snapshot()
        XCTAssertNil(removedHelper)
        XCTAssertEqual(
            try fixture.store.operationGroups.load(
                id: deleting.operationGroupID
            )?.status,
            .succeeded
        )
        let audit = await fixture.runtime.audit()
        XCTAssertEqual(
            audit.kinds,
            [.create, .start, .stop, .remove]
        )
    }

    func testCompensationRemovesOnlyDNSCreatedByThisExecution()
        async throws
    {
        let fixture = try makeDNSFixture()
        defer { fixture.cleanup() }
        let created = try await ProjectDNSLifecycleCoordinator.reconcile(
            preparation: fixture.preparation,
            planSHA256: dnsTestDigest("d"),
            store: fixture.store,
            helper: fixture.helper,
            runtime: fixture.runtime
        )
        try await ProjectDNSLifecycleCoordinator
            .compensateNewlyCreated(
                created,
                preparation: fixture.preparation,
                planSHA256: dnsTestDigest("e"),
                store: fixture.store,
                helper: fixture.helper,
                runtime: fixture.runtime
            )
        let compensatedContainer =
            await fixture.runtime.currentContainer()
        XCTAssertNil(compensatedContainer)

        let second = try makeDNSFixture()
        defer { second.cleanup() }
        _ = try await ProjectDNSLifecycleCoordinator.reconcile(
            preparation: second.preparation,
            planSHA256: dnsTestDigest("d"),
            store: second.store,
            helper: second.helper,
            runtime: second.runtime
        )
        try await ProjectDNSLifecycleCoordinator
            .compensateNewlyCreated(
                ProjectDNSLifecycleReconciliationResult(
                    newlyCreatedDNSUUIDs: []
                ),
                preparation: second.preparation,
                planSHA256: dnsTestDigest("e"),
                store: second.store,
                helper: second.helper,
                runtime: second.runtime
            )
        let retainedContainer =
            await second.runtime.currentContainer()
        XCTAssertNotNil(retainedContainer)
    }

    func testCancellationLeavesResumableIntentAndNoCreatedEffects()
        async throws
    {
        let fixture = try makeDNSFixture(behavior: .cancelCreate)
        defer { fixture.cleanup() }

        await XCTAssertThrowsErrorAsync {
            _ = try await ProjectDNSLifecycleCoordinator.reconcile(
                preparation: fixture.preparation,
                planSHA256: dnsTestDigest("d"),
                store: fixture.store,
                helper: fixture.helper,
                runtime: fixture.runtime
            )
        }

        let cancelledContainer =
            await fixture.runtime.currentContainer()
        let cancelledHelper = await fixture.helper.snapshot()
        XCTAssertNil(cancelledContainer)
        XCTAssertNil(cancelledHelper)
        let record = try XCTUnwrap(
            try fixture.store.projectDNS.list().first
        )
        XCTAssertEqual(record.lifecycleState, .creating)
        let group = try XCTUnwrap(
            try fixture.store.operationGroups.load(
                id: record.operationGroupID
            )
        )
        XCTAssertEqual(group.status, .interrupted)
    }

    func testGuardedHostAccessReservationPersistsBeforeHelperAndCleansExactly()
        async throws
    {
        let fixture = try makeDNSFixture(hostAccess: true)
        defer { fixture.cleanup() }
        await fixture.helper.failNextApply()

        do {
            _ = try await ProjectDNSLifecycleCoordinator.reconcile(
                preparation: fixture.preparation,
                planSHA256: dnsTestDigest("d"),
                store: fixture.store,
                helper: fixture.helper,
                runtime: fixture.runtime
            )
            XCTFail("Expected the injected helper failure.")
        } catch let error as DNSCoordinatorInjectedError {
            guard case .helperApply = error else {
                XCTFail("Unexpected injected failure: \(error)")
                return
            }
        } catch {
            XCTFail("Unexpected failure: \(error)")
            return
        }
        let failedApplyCount = await fixture.helper.applyCount()
        XCTAssertEqual(failedApplyCount, 1)
        let reserved = try fixture.store.networkPorts.loadProject(
            projectUUID:
                fixture.preparation.projectResourceUUID
        )
        XCTAssertEqual(reserved.count, 1)
        let reservedRecord = try XCTUnwrap(reserved.first)
        XCTAssertEqual(reservedRecord.lifecycleState, .reserved)
        XCTAssertEqual(reservedRecord.bindAddress, "192.168.70.1")
        XCTAssertEqual(reservedRecord.hostPort, 18_080)
        XCTAssertEqual(reservedRecord.protocolName, .tcp)
        let failedHelperSnapshot =
            await fixture.helper.snapshot()
        XCTAssertNil(failedHelperSnapshot)

        _ = try await ProjectDNSLifecycleCoordinator.reconcile(
            preparation: fixture.preparation,
            planSHA256: dnsTestDigest("d"),
            store: fixture.store,
            helper: fixture.helper,
            runtime: fixture.runtime
        )
        let active = try fixture.store.networkPorts.loadProject(
            projectUUID:
                fixture.preparation.projectResourceUUID
        )
        XCTAssertEqual(active.count, 1)
        let activeRecord = try XCTUnwrap(active.first)
        XCTAssertEqual(activeRecord.lifecycleState, .active)
        XCTAssertNotNil(activeRecord.observedSHA256)

        try await ProjectDNSLifecycleCoordinator.remove(
            preparation: fixture.preparation,
            planSHA256: dnsTestDigest("e"),
            store: fixture.store,
            helper: fixture.helper,
            runtime: fixture.runtime
        )
        XCTAssertTrue(
            try fixture.store.networkPorts.loadProject(
                projectUUID:
                    fixture.preparation.projectResourceUUID
            ).isEmpty
        )
        let history = try fixture.store.networkPorts.loadProject(
            projectUUID:
                fixture.preparation.projectResourceUUID,
            includeReleased: true
        )
        XCTAssertEqual(history.count, 1)
        let releasedRecord = try XCTUnwrap(history.first)
        XCTAssertEqual(releasedRecord.lifecycleState, .released)
        XCTAssertEqual(releasedRecord.finalizerState, .released)
    }

    func testGuardedHostAccessRejectsMissingOrMismatchedHelperEvidence()
        async throws
    {
        let fixture = try makeDNSFixture(hostAccess: true)
        defer { fixture.cleanup() }
        _ = try await ProjectDNSLifecycleCoordinator.reconcile(
            preparation: fixture.preparation,
            planSHA256: dnsTestDigest("d"),
            store: fixture.store,
            helper: fixture.helper,
            runtime: fixture.runtime
        )
        let record = try XCTUnwrap(
            try fixture.store.networkPorts.loadProject(
                projectUUID:
                    fixture.preparation.projectResourceUUID
            ).first
        )
        let group = try XCTUnwrap(
            try fixture.store.operationGroups.load(
                id: record.operationGroupID
            )
        )
        let batch = ProjectDNSHostAccessReservationBatch(
            desired: [record],
            stale: []
        )

        XCTAssertThrowsError(
            try ProjectDNSHostAccessReservations.commit(
                batch,
                helperSHA256: nil,
                group: group,
                store: fixture.store
            )
        )
        XCTAssertThrowsError(
            try ProjectDNSHostAccessReservations.commit(
                batch,
                helperSHA256: dnsTestDigest("9"),
                group: group,
                store: fixture.store
            )
        )
        XCTAssertEqual(
            try fixture.store.networkPorts.load(id: record.id),
            record
        )
    }

    func testGuardedHostAccessRejectsStaleActiveReservationEvidence()
        async throws
    {
        let fixture = try makeDNSFixture(hostAccess: true)
        defer { fixture.cleanup() }
        _ = try await ProjectDNSLifecycleCoordinator.reconcile(
            preparation: fixture.preparation,
            planSHA256: dnsTestDigest("d"),
            store: fixture.store,
            helper: fixture.helper,
            runtime: fixture.runtime
        )
        let record = try XCTUnwrap(
            try fixture.store.networkPorts.loadProject(
                projectUUID:
                    fixture.preparation.projectResourceUUID
            ).first
        )

        XCTAssertThrowsError(
            try ProjectDNSHostAccessReservations.requireActive(
                bindings: [dnsTestHostAccessBinding()],
                helperSHA256: dnsTestDigest("9"),
                dnsUUID: record.resourceUUID,
                preparation: fixture.preparation,
                store: fixture.store
            )
        )
    }

    func testIngressDigestMismatchRejectsHelperEvidence()
        async throws
    {
        let fixture = try makeDNSFixture(ingress: true)
        defer { fixture.cleanup() }
        await fixture.helper.mismatchNextIngressDigest()

        await XCTAssertThrowsErrorAsync {
            _ = try await ProjectDNSLifecycleCoordinator.reconcile(
                preparation: fixture.preparation,
                planSHA256: dnsTestDigest("d"),
                store: fixture.store,
                helper: fixture.helper,
                runtime: fixture.runtime
            )
        }

        let record = try XCTUnwrap(
            try fixture.store.projectDNS.list().first
        )
        XCTAssertEqual(record.lifecycleState, .creating)
        XCTAssertEqual(
            try fixture.store.operationGroups.load(
                id: record.operationGroupID
            )?.status,
            .interrupted
        )
    }

    func testIngressInactiveHelperEvidenceIsRejected()
        async throws
    {
        let fixture = try makeDNSFixture(ingress: true)
        defer { fixture.cleanup() }
        await fixture.helper.deactivateNextIngress()

        await XCTAssertThrowsErrorAsync {
            _ = try await ProjectDNSLifecycleCoordinator.reconcile(
                preparation: fixture.preparation,
                planSHA256: dnsTestDigest("d"),
                store: fixture.store,
                helper: fixture.helper,
                runtime: fixture.runtime
            )
        }

        XCTAssertTrue(try fixture.store.projectDNS.list().isEmpty)
        let helper = await fixture.helper.snapshot()
        XCTAssertNil(helper)
        let runtime = await fixture.runtime.currentContainer()
        XCTAssertNil(runtime)
        let audit = await fixture.runtime.audit()
        XCTAssertEqual(
            audit.kinds,
            [.create, .start, .stop, .remove]
        )
    }

    func testCertificateEvidencePersistsAndReleasesExactState()
        async throws
    {
        let fixture = try makeDNSFixture(
            ingress: true,
            certificate: true
        )
        defer { fixture.cleanup() }

        _ = try await ProjectDNSLifecycleCoordinator.reconcile(
            preparation: fixture.preparation,
            planSHA256: dnsTestDigest("d"),
            store: fixture.store,
            helper: fixture.helper,
            runtime: fixture.runtime
        )

        let available = try fixture.store.certificates.list(
            projectUUID:
                fixture.preparation.projectResourceUUID
        )
        XCTAssertEqual(available.count, 1)
        XCTAssertEqual(available.first?.manifestName, "api-tls")
        XCTAssertEqual(available.first?.sourceKind, .localCA)
        XCTAssertEqual(available.first?.lifecycleState, .available)
        XCTAssertEqual(available.first?.status, .available)

        try await ProjectDNSLifecycleCoordinator.remove(
            preparation: fixture.preparation,
            planSHA256: dnsTestDigest("e"),
            store: fixture.store,
            helper: fixture.helper,
            runtime: fixture.runtime
        )
        XCTAssertTrue(
            try fixture.store.certificates.list(
                projectUUID:
                    fixture.preparation.projectResourceUUID
            ).isEmpty
        )
    }
}

private enum DNSRuntimeMutationKind: Equatable, Sendable {
    case create
    case start
    case stop
    case remove
}

private struct DNSRuntimeAudit: Sendable {
    let kinds: [DNSRuntimeMutationKind]
    let intentPersisted: [Bool]
    let createdService: DesiredRuntimeService?
}

private enum DNSRuntimeBehavior: Sendable {
    case succeed
    case failCreateOnce
    case cancelCreate
    case failStopAfterEffectOnce
}

private enum DNSCoordinatorInjectedError: Error {
    case create
    case stopAfterEffect
    case helperApply
    case helperRemove
    case inventory
}

private actor DNSRuntimeDriver: ProjectDNSRuntimeDriving {
    private let store: SQLiteStateStore
    private let capabilitySHA256: String
    private let networks: [RuntimeInventoryNetwork]
    private var behavior: DNSRuntimeBehavior
    private var container: RuntimeInventoryContainer?
    private var kinds: [DNSRuntimeMutationKind] = []
    private var intentPersisted: [Bool] = []
    private var createdService: DesiredRuntimeService?
    private var inventoryFailureCountdown: Int?

    init(
        store: SQLiteStateStore,
        capabilitySHA256: String,
        behavior: DNSRuntimeBehavior,
        networks: [RuntimeInventoryNetwork] = []
    ) {
        self.store = store
        self.capabilitySHA256 = capabilitySHA256
        self.behavior = behavior
        self.networks = networks
    }

    func currentCapabilitySHA256() -> String {
        capabilitySHA256
    }

    func coreDNSImageEvidence()
        -> CoreDNSInfrastructureImageEvidence
    {
        CoreDNSInfrastructureImageEvidence(
            resolvedReference:
                CoreDNSInfrastructureImage
                    .immutableLinuxARM64Reference,
            descriptorDigest:
                "sha256:\(dnsTestDigest("a"))",
            variantDigest:
                CoreDNSInfrastructureImage.linuxARM64Digest,
            operatingSystem: "linux",
            architecture: "arm64",
            localImageAvailable: true,
            phase05PolicyAccepted: true,
            evidenceSHA256: dnsTestDigest("b")
        )
    }

    func inventory() throws -> RuntimeInventory {
        if let inventoryFailureCountdown {
            if inventoryFailureCountdown == 0 {
                self.inventoryFailureCountdown = nil
                throw DNSCoordinatorInjectedError.inventory
            }
            self.inventoryFailureCountdown =
                inventoryFailureCountdown - 1
        }
        return try RuntimeInventoryBuilder.build(
            machine: RuntimeInventoryMachine(
                state: .running,
                operatingSystem: "macOS 26.0",
                architecture: "arm64",
                runtimeVersion: "1.1.0",
                services: []
            ),
            containers: container.map { [$0] } ?? [],
            images: [],
            networks: networks,
            volumes: []
        )
    }

    func mutate(_ mutation: ProjectDNSRuntimeMutation) throws {
        switch mutation {
        case .create(
            let service,
            let resourceIdentifier,
            let context,
            _
        ):
            kinds.append(.create)
            intentPersisted.append(
                hasIntent(context: context, lifecycle: .creating)
            )
            switch behavior {
            case .failCreateOnce:
                behavior = .succeed
                throw DNSCoordinatorInjectedError.create
            case .cancelCreate:
                throw CancellationError()
            case .succeed, .failStopAfterEffectOnce:
                break
            }
            createdService = service
            container = try makeContainer(
                service: service,
                resourceIdentifier: resourceIdentifier,
                context: context,
                lifecycle: .created
            )
        case .start(
            _,
            let resourceIdentifier,
            let context,
            _
        ):
            kinds.append(.start)
            intentPersisted.append(
                hasIntent(context: context, lifecycle: .creating)
            )
            guard let existing = container,
                  existing.runtimeID == resourceIdentifier else {
                throw DNSCoordinatorInjectedError.create
            }
            container = replacingLifecycle(
                existing,
                .running
            )
        case .stop(
            _,
            let resourceIdentifier,
            let expectedOwnership,
            let context,
            _
        ):
            kinds.append(.stop)
            intentPersisted.append(
                hasIntent(context: context, lifecycle: .deleting) ||
                    hasIntent(context: context, lifecycle: .creating)
            )
            guard let existing = container,
                  existing.runtimeID == resourceIdentifier,
                  existing.ownership == expectedOwnership else {
                throw DNSCoordinatorInjectedError.create
            }
            let stoppedNetworks = existing.networks.map {
                RuntimeInventoryNetworkAttachment(
                    networkID: $0.networkID,
                    interfaceName: $0.interfaceName,
                    addresses: [],
                    gateway: $0.gateway,
                    macAddress: $0.macAddress
                )
            }
            container = replacingLifecycle(
                existing,
                .exited,
                networks: stoppedNetworks
            )
            if behavior == .failStopAfterEffectOnce {
                behavior = .succeed
                throw DNSCoordinatorInjectedError.stopAfterEffect
            }
        case .remove(
            _,
            let resourceIdentifier,
            let expectedOwnership,
            let context,
            _
        ):
            kinds.append(.remove)
            intentPersisted.append(
                hasIntent(context: context, lifecycle: .deleting)
            )
            guard container?.runtimeID == resourceIdentifier,
                  container?.ownership == expectedOwnership else {
                throw DNSCoordinatorInjectedError.create
            }
            container = nil
        }
    }

    func seedConflict(
        projectUUID: String,
        projectName: String
    ) {
        let identity = RuntimeServiceIdentity(
            projectName: projectName,
            serviceName: "hostwright-dns"
        )
        container = RuntimeInventoryContainer(
            runtimeID: identity.managedResourceIdentifier,
            name: identity.managedResourceIdentifier,
            imageReference: "unmanaged.invalid/example",
            lifecycle: .running,
            health: RuntimeInventoryHealth(
                availability: .notConfigured
            ),
            labels: [],
            ownership: nil,
            initConfiguration: RuntimeInventoryInitConfiguration(
                executable: "example",
                arguments: [],
                environment: []
            ),
            ports: [],
            mounts: [],
            networks: [],
            services: []
        )
        _ = projectUUID
    }

    func audit() -> DNSRuntimeAudit {
        DNSRuntimeAudit(
            kinds: kinds,
            intentPersisted: intentPersisted,
            createdService: createdService
        )
    }

    func currentContainer() -> RuntimeInventoryContainer? {
        container
    }

    func failInventory(afterSuccessfulCalls count: Int) {
        inventoryFailureCountdown = count
    }

    private func hasIntent(
        context: RuntimeMutationContext,
        lifecycle: NetworkStateResourceLifecycle
    ) -> Bool {
        guard let record = try? store.projectDNS.load(
            id: context.resourceUUID
        ),
        record.lifecycleState == lifecycle,
        record.fencingToken == context.fencingToken,
        let group = try? store.operationGroups.load(
            id: record.operationGroupID
        ),
        group.status == .active,
        group.intentJSONRedacted.contains(
            context.capabilitySHA256
        ) else {
            return false
        }
        return true
    }

    private func makeContainer(
        service: DesiredRuntimeService,
        resourceIdentifier: String,
        context: RuntimeMutationContext,
        lifecycle: RuntimeInventoryLifecycleState
    ) throws -> RuntimeInventoryContainer {
        var labels = try RuntimeManagedResourceIdentity.labels(
            for: service.identity,
            resourceIdentifier: resourceIdentifier,
            context: context
        )
        labels.merge(service.labels) { _, desired in desired }
        return RuntimeInventoryContainer(
            runtimeID: resourceIdentifier,
            name: resourceIdentifier,
            imageReference: service.image,
            lifecycle: lifecycle,
            health: RuntimeInventoryHealth(
                availability: .notConfigured
            ),
            labels: labels.sorted {
                $0.key < $1.key
            }.map {
                RuntimeInventoryLabel(
                    key: $0.key,
                    value: $0.value
                )
            },
            ownership: RuntimeInventoryOwnershipEvidence(
                resourceUUID: context.resourceUUID,
                projectUUID: context.projectResourceUUID,
                resourceGeneration: context.resourceGeneration,
                projectGeneration: context.projectGeneration,
                providerID: context.providerID,
                providerGeneration:
                    context.providerGeneration,
                fencingToken: context.fencingToken
            ),
            initConfiguration: RuntimeInventoryInitConfiguration(
                executable: "coredns",
                arguments: service.command,
                environment: []
            ),
            ports: [],
            mounts: service.mounts.map {
                RuntimeInventoryMount(
                    source: $0.source,
                    target: $0.target,
                    kind: .bind,
                    access: .readOnly
                )
            },
            networks: service.networks.map {
                RuntimeInventoryNetworkAttachment(
                    networkID: $0.networkRuntimeIdentifier,
                    addresses: [
                        "192.168.70.53",
                    ]
                )
            },
            services: []
        )
    }

    private func replacingLifecycle(
        _ value: RuntimeInventoryContainer,
        _ lifecycle: RuntimeInventoryLifecycleState,
        networks:
            [RuntimeInventoryNetworkAttachment]? = nil
    ) -> RuntimeInventoryContainer {
        RuntimeInventoryContainer(
            runtimeID: value.runtimeID,
            name: value.name,
            imageID: value.imageID,
            imageReference: value.imageReference,
            lifecycle: lifecycle,
            health: value.health,
            labels: value.labels,
            ownership: value.ownership,
            initConfiguration: value.initConfiguration,
            ports: value.ports,
            mounts: value.mounts,
            networks: networks ?? value.networks,
            allocation: value.allocation,
            usage: value.usage,
            services: value.services
        )
    }
}

private actor DNSHelperDriver: ProjectDNSHelperDriving {
    private let root: String
    private var active:
        (identity: ProjectDNSHelperIdentity, observation: ProjectDNSHelperObservation)?
    private var shouldFailNextApply = false
    private var shouldFailNextRemove = false
    private var ingressEvidenceMismatch: IngressEvidenceMismatch?
    private var applications = 0
    private var predecessorFencingTokens: [String?] = []
    private var policyPlan: NetworkPolicyPlan?
    private var ingressBindings: [ProjectIngressListenerBinding] = []

    init(root: String) {
        self.root = root
    }

    func status(
        identity: ProjectDNSHelperIdentity
    ) -> ProjectDNSHelperObservation {
        guard let active else {
            return ProjectDNSHelperObservation(
                disposition: .absent,
                corefilePath: nil,
                corefileSHA256: nil
            )
        }
        guard active.identity == identity else {
            return ProjectDNSHelperObservation(
                disposition: .conflicting,
                corefilePath: nil,
                corefileSHA256: nil
            )
        }
        return active.observation
    }

    func apply(
        identity: ProjectDNSHelperIdentity,
        corefile: String,
        hostAccessBindings: [ProjectDNSHostAccessBinding],
        ingressBindings: [ProjectIngressListenerBinding],
        certificateBindings: [ProjectCertificateRequestBinding],
        policyPlan: NetworkPolicyPlan?,
        predecessorFencingToken: String?
    ) throws -> ProjectDNSHelperObservation {
        applications += 1
        predecessorFencingTokens.append(
            predecessorFencingToken
        )
        if shouldFailNextApply {
            shouldFailNextApply = false
            throw DNSCoordinatorInjectedError.helperApply
        }
        if let active {
            if active.identity == identity,
               active.observation.corefileSHA256 ==
                dnsTestSHA256(corefile),
               active.observation.hostAccessSHA256 ==
                dnsTestHostAccessSHA256(hostAccessBindings),
               active.observation.ingressSHA256 ==
                dnsTestIngressSHA256(ingressBindings),
               active.observation.certificateSHA256 ==
                dnsTestCertificateSHA256(certificateBindings),
               active.observation.policySHA256 ==
                policyPlan?.sha256 {
                return active.observation
            }
            guard active.identity.projectUUID ==
                    identity.projectUUID,
                  active.identity.dnsUUID == identity.dnsUUID,
                  active.identity.generation <
                    identity.generation,
                  predecessorFencingToken ==
                    active.identity.fencingToken else {
                return ProjectDNSHelperObservation(
                    disposition: .conflicting,
                    corefilePath: nil,
                    corefileSHA256: nil
                )
            }
        } else if predecessorFencingToken != nil {
            return ProjectDNSHelperObservation(
                disposition: .conflicting,
                corefilePath: nil,
                corefileSHA256: nil
            )
        }
        let mismatch = ingressEvidenceMismatch
        ingressEvidenceMismatch = nil
        let observation = ProjectDNSHelperObservation(
            disposition: .active,
            corefilePath:
                "\(root)/\(identity.projectUUID)/\(identity.dnsUUID)/active/Corefile",
            corefileSHA256: dnsTestSHA256(corefile),
            hostAccessSHA256:
                dnsTestHostAccessSHA256(hostAccessBindings),
            ingressSHA256: mismatch == .digest
                ? dnsTestSHA256("wrong-ingress")
                : dnsTestIngressSHA256(ingressBindings),
            ingressActive: mismatch != .inactive,
            certificateSHA256:
                dnsTestCertificateSHA256(certificateBindings),
            certificateActive: true,
            certificateEvidenceSHA256:
                certificateBindings.isEmpty
                    ? nil
                    : dnsTestDigest("8"),
            certificateSummaries:
                certificateBindings.map {
                    ProjectDNSCertificateSummary(
                        name: $0.name,
                        certificateUUID: $0.certificateUUID,
                        source: $0.source,
                        certificateSHA256:
                            dnsTestDigest("1"),
                        issuerCertificateSHA256:
                            $0.source == .imported
                                ? nil
                                : dnsTestDigest("2"),
                        dnsNames: $0.dnsNames,
                        notValidBefore: Date(
                            timeIntervalSince1970:
                                1_774_000_000
                        ),
                        notValidAfter: Date(
                            timeIntervalSince1970:
                                1_805_536_000
                        ),
                        revocationStatus: "unavailable",
                        renewalNeeded: false
                    )
                },
            policySHA256: policyPlan?.sha256,
            policyActive: true
        )
        self.policyPlan = policyPlan
        self.ingressBindings = ingressBindings
        active = (identity, observation)
        return observation
    }

    func remove(
        identity: ProjectDNSHelperIdentity
    ) throws -> ProjectDNSHelperObservation {
        if shouldFailNextRemove {
            shouldFailNextRemove = false
            throw DNSCoordinatorInjectedError.helperRemove
        }
        guard let active else {
            return ProjectDNSHelperObservation(
                disposition: .absent,
                corefilePath: nil,
                corefileSHA256: nil
            )
        }
        guard active.identity == identity else {
            return ProjectDNSHelperObservation(
                disposition: .conflicting,
                corefilePath: nil,
                corefileSHA256: nil
            )
        }
        self.active = nil
        policyPlan = nil
        ingressBindings = []
        return ProjectDNSHelperObservation(
            disposition: .absent,
            corefilePath: nil,
            corefileSHA256: nil
        )
    }

    func failNextApply() {
        shouldFailNextApply = true
    }

    func failNextRemove() {
        shouldFailNextRemove = true
    }

    func mismatchNextIngressDigest() {
        ingressEvidenceMismatch = .digest
    }

    func deactivateNextIngress() {
        ingressEvidenceMismatch = .inactive
    }

    func snapshot() -> ProjectDNSHelperObservation? {
        active?.observation
    }

    func replaceFence(_ token: String) {
        guard let identity = active?.identity else { return }
        active?.identity = .init(projectUUID: identity.projectUUID, dnsUUID: identity.dnsUUID,
                                 generation: identity.generation, fencingToken: token)
    }

    func activeIdentity() -> ProjectDNSHelperIdentity? {
        active?.identity
    }

    func currentPolicyPlan() -> NetworkPolicyPlan? {
        policyPlan
    }

    func currentIngressBindings() -> [ProjectIngressListenerBinding] {
        ingressBindings
    }

    func applyCount() -> Int {
        applications
    }

    func appliedPredecessorFencingTokens() -> [String?] {
        predecessorFencingTokens
    }
}

private enum IngressEvidenceMismatch {
    case digest
    case inactive
}

private struct DNSCoordinatorFixture {
    let root: URL
    let store: SQLiteStateStore
    let preparation: LifecycleCommandPreparation
    let readyObservedState: ObservedRuntimeState
    let helper: DNSHelperDriver
    let runtime: DNSRuntimeDriver

    func cleanup() {
        try? FileManager.default.removeItem(at: root)
    }
}

private func makeDNSFixture(
    seedNetworks: Bool = true,
    behavior: DNSRuntimeBehavior = .succeed,
    hostAccess: Bool = false,
    ingress: Bool = false,
    ingressService: String = "api",
    certificate: Bool = false,
    networkPolicy: HostwrightServiceNetworkPolicy? = nil
) throws -> DNSCoordinatorFixture {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent(
            "hostwright-project-dns-\(UUID().uuidString)",
            isDirectory: true
        )
    try FileManager.default.createDirectory(
        at: root,
        withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700]
    )
    let store = SQLiteStateStore(
        path: root.appendingPathComponent("state.sqlite").path
    )
    try store.migrate()
    let projectID = "project-dns-coordinator"
    try store.desiredStates.saveManifestSnapshot(
        projectID: projectID,
        manifestPath: "hostwright.yaml",
        manifestHash: dnsTestDigest("a"),
        desiredGeneration: 1,
        manifest: HostwrightManifest(
            version: 3,
            project: "dns-coordinator",
            services: []
        ),
        timestamp: "2026-07-26T12:00:00Z",
        mutationProvider:
            RuntimeProviderID.appleContainerCLI.rawValue
    )
    let projectUUID = try store.desiredStates
        .loadProject(id: projectID).resourceUUID
    let network = try DesiredRuntimeNetwork(
        identity: RuntimeNetworkIdentity(
            logicalName: "backend",
            projectUUID: projectUUID
        ),
        mode: .nat,
        ipv4: .automatic,
        ipv6: .automatic
    )
    if seedNetworks {
        try seedAvailableDNSNetwork(
            network,
            projectID: projectID,
            projectUUID: projectUUID,
            store: store
        )
    }
    let attachment = try RuntimeDesiredNetworkAttachment(
        network: network.identity,
        aliases: ["api-internal"]
    )
    let service = DesiredRuntimeService(
        identity: RuntimeServiceIdentity(
            projectName: "dns-coordinator",
            serviceName: "api",
            instanceName: "api-0"
        ),
        logicalServiceName: "api",
        image: "example.invalid/api@sha256:\(dnsTestDigest("c"))",
        hostAccess: hostAccess
            ? [
                HostwrightHostAccessEndpoint(
                    hostname: "host-api.internal",
                    protocolName: .tcp,
                    addressClass: .loopback,
                    port: 18_080
                ),
            ]
            : [],
        networkPolicy: networkPolicy,
        networks: [attachment]
    )
    let observed = ObservedRuntimeState(
        projectName: "dns-coordinator",
        services: []
    )
    let readyObserved = ObservedRuntimeState(
        projectName: "dns-coordinator",
        services: [
            ObservedRuntimeService(
                identity: service.identity,
                resourceIdentifier:
                    service.identity.managedResourceIdentifier,
                image: service.image,
                lifecycleState: .running,
                healthState: .notConfigured,
                networks: [
                    RuntimeNetworkAttachment(
                        name: network.identity.runtimeIdentifier,
                        ipv4Address: "192.168.70.20"
                    ),
                ]
            ),
        ]
    )
    let preparation = LifecycleCommandPreparation(
        manifestSHA256: dnsTestDigest("a"),
        manifestBaseDirectory: root.path,
        desiredState: DesiredRuntimeState(
            projectName: "dns-coordinator",
            networks: [network],
            services: [service]
        ),
        certificates: certificate
            ? [
                "api-tls": HostwrightCertificateDeclaration(
                    source: .localCA
                ),
            ]
            : [:],
        ingress: ingress || certificate
            ? [
                "api": HostwrightIngressListener(
                    port: 18_080,
                    certificate: certificate
                        ? "api-tls"
                        : nil,
                    routes: [
                        HostwrightIngressRoute(
                            hostname: "api.local",
                            targetService: ingressService,
                            targetPort: 8_080
                        ),
                    ]
                ),
            ]
            : [:],
        observedState: observed,
        observationSHA256: dnsTestDigest("b"),
        projectID: projectID,
        projectResourceUUID: projectUUID,
        projectGeneration: 1,
        providerID: .appleContainerCLI,
        providerGeneration: 1,
        capabilitySHA256: dnsTestDigest("d"),
        planFencingToken: dnsTestUUID(
            kind: "plan-fence",
            projectID
        )
    )
    let helperRoot = root
        .appendingPathComponent("helper", isDirectory: true)
        .path
    return DNSCoordinatorFixture(
        root: root,
        store: store,
        preparation: preparation,
        readyObservedState: readyObserved,
        helper: DNSHelperDriver(root: helperRoot),
        runtime: DNSRuntimeDriver(
            store: store,
            capabilitySHA256: preparation.capabilitySHA256,
            behavior: behavior,
            networks: hostAccess
                ? [
                    RuntimeInventoryNetwork(
                        runtimeID:
                            network.identity.runtimeIdentifier,
                        name:
                            network.identity.runtimeIdentifier,
                        kind: "nat",
                        addresses: [
                            "192.168.70.0/24",
                            "192.168.70.1",
                        ],
                        labels: [
                            RuntimeInventoryLabel(
                                key:
                                    RuntimeManagedResourceIdentity
                                        .managedLabel,
                                value: "true"
                            ),
                        ],
                        ownership:
                            RuntimeInventoryOwnershipEvidence(
                                resourceUUID:
                                    network.identity.resourceUUID,
                                projectUUID: projectUUID,
                                resourceGeneration: 2,
                                projectGeneration: 1,
                                providerID:
                                    .appleContainerCLI,
                                providerGeneration: 1,
                                fencingToken: dnsTestUUID(
                                    kind:
                                        "network-runtime-fence",
                                    network.identity
                                        .resourceUUID
                                )
                            )
                    ),
                ]
                : []
        )
    )
}

private func seedAvailableDNSNetwork(
    _ network: DesiredRuntimeNetwork,
    projectID: String,
    projectUUID: String,
    store: SQLiteStateStore
) throws {
    let groupID = dnsTestUUID(
        kind: "network-seed-operation",
        network.identity.resourceUUID
    )
    let fence = dnsTestUUID(
        kind: "network-seed-fence",
        network.identity.resourceUUID
    )
    let now = "2026-07-26T12:00:00Z"
    let group = OperationGroupRecord(
        id: groupID,
        operationID: groupID,
        groupKind: "network-resource",
        projectID: projectID,
        serviceName: nil,
        plannedActionType: "create",
        status: .active,
        groupIdempotencyKey: dnsTestDigest("e"),
        planHash: dnsTestDigest("f"),
        checkpoint: "intent-persisted",
        lockOwner: "test",
        lockExpiresAt: "2026-07-27T12:00:00Z",
        rollbackAvailable: true,
        manualRecoveryHintRedacted: "",
        createdAt: now,
        updatedAt: now,
        metadataJSONRedacted: "{}",
        fencingToken: fence,
        intentJSONRedacted: "{}",
        compensationJSONRedacted: "[]",
        verificationJSONRedacted: "{}"
    )
    _ = try XCTUnwrap(
        store.operationGroups.acquire(group).acquired
    )
    let creating = NetworkStateResourceRecord(
        id: network.identity.resourceUUID,
        projectUUID: projectUUID,
        name: network.identity.logicalName,
        runtimeName: network.identity.runtimeIdentifier,
        generation: 1,
        providerID: RuntimeProviderID.appleContainerCLI.rawValue,
        providerGeneration: 1,
        fencingToken: fence,
        driver: .nat,
        requestedIPv4: .auto,
        requestedIPv6: .auto,
        observedIPv4: [],
        observedIPv6: [],
        desiredSHA256: dnsTestDigest("a"),
        observedSHA256: nil,
        lifecycleState: .creating,
        finalizerState: .pending,
        operationGroupID: groupID,
        createdAt: now,
        updatedAt: now
    )
    try store.networks.saveNetwork(creating)
    let available = NetworkStateResourceRecord(
        id: creating.id,
        projectUUID: creating.projectUUID,
        name: creating.name,
        runtimeName: creating.runtimeName,
        generation: 2,
        providerID: creating.providerID,
        providerGeneration: creating.providerGeneration,
        fencingToken: creating.fencingToken,
        driver: creating.driver,
        requestedIPv4: creating.requestedIPv4,
        requestedIPv6: creating.requestedIPv6,
        observedIPv4: ["192.168.70.2"],
        observedIPv6: [],
        desiredSHA256: creating.desiredSHA256,
        observedSHA256: dnsTestDigest("b"),
        lifecycleState: .available,
        finalizerState: .active,
        operationGroupID: groupID,
        createdAt: now,
        updatedAt: now
    )
    try store.networks.saveNetwork(
        available,
        replacing: NetworkStateExpectedVersion(
            generation: 1,
            fencingToken: fence
        )
    )
    try store.operationGroups.finish(
        groupID: groupID,
        status: .succeeded,
        checkpoint: "state-committed",
        manualRecoveryHintRedacted: "",
        updatedAt: now,
        metadataJSONRedacted: "{}"
    )
}

private extension LifecycleCommandPreparation {
    func replacingProvider(
        _ providerID: RuntimeProviderID
    ) -> LifecycleCommandPreparation {
        LifecycleCommandPreparation(
            manifestSHA256: manifestSHA256,
            manifestBaseDirectory: manifestBaseDirectory,
            mappingIssues: mappingIssues,
            desiredState: desiredState,
            ingress: ingress,
            previousDesiredState: previousDesiredState,
            observedState: observedState,
            observationSHA256: observationSHA256,
            projectID: projectID,
            projectResourceUUID: projectResourceUUID,
            projectGeneration: projectGeneration,
            providerID: providerID,
            providerGeneration: providerGeneration,
            capabilitySHA256: capabilitySHA256,
            planFencingToken: planFencingToken,
            resourceBindings: resourceBindings,
            unmanagedResourceIdentifiers:
                unmanagedResourceIdentifiers
        )
    }
}

private func dnsTestDigest(
    _ character: Character
) -> String {
    String(repeating: String(character), count: 64)
}

private func dnsTestUUID(
    kind: String,
    _ identifier: String
) -> String {
    HostwrightResourceUUID.legacy(
        kind: kind,
        identifier: identifier
    )
}

private func dnsTestSHA256(
    _ value: String
) -> String {
    SHA256.hash(data: Data(value.utf8))
        .map { String(format: "%02x", $0) }
        .joined()
}

private func dnsTestHostAccessBinding()
    -> ProjectDNSHostAccessBinding
{
    ProjectDNSHostAccessBinding(
        hostname: "host-api.internal",
        protocolName: .tcp,
        addressClass: .loopback,
        listenAddress: "192.168.70.1",
        clientCIDR: "192.168.70.0/24",
        targetAddress: "127.0.0.1",
        port: 18_080
    )
}

private func dnsTestHostAccessSHA256(
    _ value: [ProjectDNSHostAccessBinding]
) -> String? {
    guard !value.isEmpty else { return nil }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [
        .sortedKeys,
        .withoutEscapingSlashes,
    ]
    guard let data = try? encoder.encode(
        value.sorted(
            by: ProjectDNSHostAccessBinding.canonicalPrecedes
        )
    ) else {
        return nil
    }
    return SHA256.hash(data: data)
        .map { String(format: "%02x", $0) }
        .joined()
}

private func dnsTestIngressSHA256(
    _ value: [ProjectIngressListenerBinding]
) -> String? {
    guard !value.isEmpty else { return nil }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [
        .sortedKeys,
        .withoutEscapingSlashes,
    ]
    guard let data = try? encoder.encode(
        value.sorted(
            by: ProjectIngressListenerBinding.canonicalPrecedes
        )
    ) else {
        return nil
    }
    return SHA256.hash(data: data)
        .map { String(format: "%02x", $0) }
        .joined()
}

private func dnsTestCertificateSHA256(
    _ value: [ProjectCertificateRequestBinding]
) -> String? {
    guard !value.isEmpty else { return nil }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [
        .sortedKeys,
        .withoutEscapingSlashes,
    ]
    guard let data = try? encoder.encode(
        value.sorted(
            by: ProjectCertificateRequestBinding.canonicalPrecedes
        )
    ) else {
        return nil
    }
    return SHA256.hash(data: data)
        .map { String(format: "%02x", $0) }
        .joined()
}

private func XCTAssertThrowsErrorAsync(
    _ expression: () async throws -> Void,
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    do {
        try await expression()
        XCTFail(
            "Expected async expression to throw.",
            file: file,
            line: line
        )
    } catch {}
}
