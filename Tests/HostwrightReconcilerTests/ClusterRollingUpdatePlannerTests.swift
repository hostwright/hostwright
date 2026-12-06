import Foundation
import HostwrightManifest
import HostwrightReconciler
import XCTest

final class ClusterRollingUpdatePlannerTests: XCTestCase {
    private let project = UUID()
    private let control = UUID()
    private let firstWorker = UUID()
    private let secondWorker = UUID()

    func testCrossNodeWaveEnforcesServiceBudgetAndPreservesPromotionGates() throws {
        let current = try manifest(replicas: 3, minimumAvailable: 2, maxUnavailable: 2)
        var desired = current
        desired.services[0].image = "local/web:v2"
        desired.services[0].update.stableObservation = 15
        let slots = replicas(service: "web", count: 3)
        let planner = try make(current: current, desired: desired, slots: slots)
        let resources = slots.map { _ in UUID() }
        let available = Dictionary(uniqueKeysWithValues: zip(slots, resources.map {
            ClusterRollingUpdatePlanner.Observation(resourceUUID: $0, available: true)
        }))
        let wave = try planner.nextWave(observations: available, eligibleNodes: [firstWorker, secondWorker], parallelism: 3)
        XCTAssertEqual(wave.status, .planned)
        XCTAssertEqual(wave.workers.map(\.nodeUUID), [firstWorker])
        let replica = try XCTUnwrap(wave.workers.first?.replicas.first)
        XCTAssertEqual(replica.placement, slots[0])
        XCTAssertEqual(replica.observedResourceUUID, resources[0])
        XCTAssertEqual(replica.minimumAvailable, 2)
        XCTAssertEqual(wave.held.map(\.placement), Array(slots.dropFirst()))
        XCTAssertTrue(wave.held.allSatisfy { $0.reason == .disruptionBudget && $0.minimumAvailable == 2 && $0.availableAfterDisruption == 1 })
        XCTAssertEqual(replica.steps.map(\.action), [.validate, .stop, .create, .start, .verify, .verify, .verify, .verify, .promote, .retire])
        let byCondition = Dictionary(uniqueKeysWithValues: replica.steps.filter { $0.stableObservationSeconds == nil }.compactMap { step in
            step.requiredCondition.map { ($0, step) }
        })
        let readiness = try XCTUnwrap(byCondition["probe-readiness"])
        let liveness = try XCTUnwrap(byCondition["probe-liveness"])
        let stability = try XCTUnwrap(replica.steps.first { $0.stableObservationSeconds != nil })
        let promote = try XCTUnwrap(byCondition["revision-healthy"])
        let retire = try XCTUnwrap(byCondition["candidate-promoted"])
        XCTAssertEqual(liveness.dependsOn, [readiness.id])
        XCTAssertEqual(stability.dependsOn, [liveness.id])
        XCTAssertEqual(stability.stableObservationSeconds, 15)
        XCTAssertEqual(promote.dependsOn, [stability.id])
        XCTAssertEqual(retire.dependsOn, [promote.id])

    }

    func testUnobservedReplicaProducesAZeroProgressWave() throws {
        let current = try manifest(replicas: 2, minimumAvailable: 1, maxUnavailable: 1)
        var desired = current
        desired.services[0].image = "local/web:v2"
        let slots = replicas(service: "web", count: 2)
        let planner = try make(current: current, desired: desired, slots: slots)
        let wave = try planner.nextWave(
            observations: [slots[0]: .init(resourceUUID: UUID(), available: true)],
            eligibleNodes: [firstWorker, secondWorker], parallelism: 2
        )
        XCTAssertTrue(wave.workers.isEmpty)
        XCTAssertEqual(wave.status, .blocked)
        XCTAssertEqual(wave.held.first(where: { $0.placement == slots[0] })?.reason, .disruptionBudget)
        XCTAssertEqual(wave.held.first(where: { $0.placement == slots[1] })?.reason, .workerObservationUnavailable)
    }

    func testWaveUsesTheStricterCommittedOrRequestedUpdateBudget() throws {
        let slots = replicas(service: "web", count: 3)
        let observations = Dictionary(uniqueKeysWithValues: slots.map {
            ($0, ClusterRollingUpdatePlanner.Observation(resourceUUID: UUID(), available: true))
        })
        for (committedLimit, requestedLimit) in [(1, 2), (2, 1)] {
            let current = try manifest(replicas: 3, minimumAvailable: 1, maxUnavailable: committedLimit)
            var desired = current
            desired.services[0].image = "local/web:v2"
            desired.services[0].update.maxUnavailable = requestedLimit
            let planner = try make(current: current, desired: desired, slots: slots)
            let wave = try planner.nextWave(observations: observations, eligibleNodes: [firstWorker, secondWorker], parallelism: 3)
            XCTAssertEqual(wave.workers.flatMap(\.replicas).map(\.placement), [slots[0]])
            XCTAssertEqual(wave.held.map(\.placement), Array(slots.dropFirst()))
            XCTAssertTrue(wave.held.allSatisfy { $0.reason == .disruptionBudget && $0.minimumAvailable == 2 })
        }
    }

    func testUnsettledDisruptionHoldsItsReplicaAndConsumesAvailableBudget() throws {
        let current = try manifest(replicas: 3, minimumAvailable: 2, maxUnavailable: 1)
        var desired = current
        desired.services[0].image = "local/web:v2"
        let slots = replicas(service: "web", count: 3)
        let planner = try make(current: current, desired: desired, slots: slots)
        let observations = Dictionary(uniqueKeysWithValues: slots.map {
            ($0, ClusterRollingUpdatePlanner.Observation(resourceUUID: UUID(), available: true))
        })
        let eligible: Set<UUID> = [firstWorker, secondWorker]
        let wave = try planner.nextWave(observations: observations, eligibleNodes: eligible, parallelism: 3,
                                        disruptionsInFlight: [slots[1]])
        XCTAssertEqual(wave.status, .blocked)
        XCTAssertTrue(wave.workers.isEmpty)
        XCTAssertEqual(wave.held.filter { $0.reason == .disruptionInFlight }.map(\.placement), [slots[1]])
        let budgetHeld = wave.held.filter { $0.reason == .disruptionBudget }
        XCTAssertEqual(Set(budgetHeld.map(\.placement)), [slots[0], slots[2]])
        XCTAssertTrue(budgetHeld.allSatisfy { $0.availableAfterDisruption == 1 && $0.minimumAvailable == 2 })

        let settled = try planner.nextWave(observations: observations, eligibleNodes: eligible, parallelism: 3)
        XCTAssertEqual(settled.workers.flatMap(\.replicas).map(\.placement), [slots[0]])
    }

    func testCompletedReplicaUsesExactFreshReplacementForTheNextWaveBudget() throws {
        let current = try manifest(replicas: 2, minimumAvailable: 1, maxUnavailable: 1)
        var desired = current
        desired.services[0].image = "local/web:v2"
        let slots = replicas(service: "web", count: 2)
        let planner = try make(current: current, desired: desired, slots: slots)
        let first = slots[0]
        let second = slots[1]
        let replacement = UUID()
        let pending = ClusterRollingUpdatePlanner.Observation(resourceUUID: UUID(), available: true)
        let eligible: Set<UUID> = [firstWorker, secondWorker]
        let completed = [first: replacement]

        let ready = try planner.nextWave(observations: [first: .init(resourceUUID: replacement, available: true), second: pending],
            eligibleNodes: eligible, parallelism: 2, completedReplacements: completed)
        XCTAssertEqual(ready.workers.flatMap(\.replicas).map(\.placement), [second])
        for observed in [ClusterRollingUpdatePlanner.Observation(resourceUUID: UUID(), available: true),
                         .init(resourceUUID: replacement, available: false)] {
            let blocked = try planner.nextWave(observations: [first: observed, second: pending], eligibleNodes: eligible,
                parallelism: 2, completedReplacements: completed)
            XCTAssertEqual(blocked.status, .blocked)
            XCTAssertTrue(blocked.workers.isEmpty)
            XCTAssertEqual(blocked.held.filter { $0.reason == .disruptionBudget }.map(\.placement), [second])
        }
    }

    func testRequestedRollingPolicyDoesNotBypassAnUnsupportedCommittedPolicy() throws {
        let slots = replicas(service: "web", count: 2)
        let observations = Dictionary(uniqueKeysWithValues: slots.map {
            ($0, ClusterRollingUpdatePlanner.Observation(resourceUUID: UUID(), available: true))
        })
        var desired = try manifest(replicas: 2, minimumAvailable: 1, maxUnavailable: 1)
        desired.services[0].image = "local/web:v2"
        let scenarios: [(HostwrightUpdateStrategy, Int, ClusterRollingUpdatePlanner.Wave.Hold.Reason)] = [
            (.rolling, 1, .surgeReservationRequired),
            (.recreate, 0, .unsupportedUpdateStrategy),
        ]
        for (strategy, surge, reason) in scenarios {
            var current = desired
            current.services[0].image = "local/web:v1"
            current.services[0].update.strategy = strategy
            current.services[0].update.maxSurge = surge
            let planner = try make(current: current, desired: desired, slots: slots)
            let wave = try planner.nextWave(observations: observations, eligibleNodes: [firstWorker, secondWorker], parallelism: 2)
            XCTAssertTrue(wave.workers.isEmpty)
            XCTAssertEqual(wave.held.map(\.reason), [reason, reason])
        }
    }

    func testChangedDependencyRestrictsTheNextWaveToThePrerequisiteService() throws {
        var current = try manifest(replicas: 2, minimumAvailable: 1, maxUnavailable: 1)
        var dependency = current.services[0]
        dependency.name = "api"
        dependency.image = "local/api:v1"
        current.services[0].dependsOn["api"] = .ready
        current.services.append(dependency)
        var desired = current
        desired.services[0].image = "local/web:v2"
        desired.services[1].image = "local/api:v2"
        let slots = replicas(service: "api", count: 2) + replicas(service: "web", count: 2)
        let planner = try make(current: current, desired: desired, slots: slots)
        let observations = Dictionary(uniqueKeysWithValues: slots.map {
            ($0, ClusterRollingUpdatePlanner.Observation(resourceUUID: UUID(), available: true))
        })
        let wave = try planner.nextWave(observations: observations, eligibleNodes: [firstWorker, secondWorker], parallelism: 4)
        XCTAssertEqual(wave.workers.flatMap(\.replicas).map(\.placement), [slots[0]])
        XCTAssertEqual(wave.held.filter { $0.reason == .dependencyPromotionRequired }.map(\.requiredServices), [["api"], ["api"]])

        desired.services[1] = current.services[1]
        let dependentOnly = try make(current: current, desired: desired, slots: slots)
        let missing = try dependentOnly.nextWave(
            observations: observations.filter { $0.key.serviceName == "web" }, eligibleNodes: [firstWorker, secondWorker], parallelism: 4
        )
        XCTAssertEqual(missing.status, .blocked)
        XCTAssertTrue(missing.held.allSatisfy { $0.reason == .dependencyObservationUnavailable })
        let ready = try dependentOnly.nextWave(observations: observations, eligibleNodes: [firstWorker, secondWorker], parallelism: 4)
        let replica = try XCTUnwrap(ready.workers.first?.replicas.first)
        XCTAssertEqual(replica.steps.first?.requiredServices, ["api": "ready"])
        XCTAssertEqual(replica.steps.first(where: { $0.action == .promote })?.requiredServices, ["api": "ready"])
        let unsettled = try dependentOnly.nextWave(observations: observations, eligibleNodes: [firstWorker, secondWorker], parallelism: 4,
                                                   disruptionsInFlight: [slots[0]])
        XCTAssertEqual(unsettled.status, .blocked)
        XCTAssertEqual(unsettled.held.map(\.reason), [.dependencyObservationUnavailable, .dependencyObservationUnavailable])
    }

    func testSurgePreviewHoldsWithoutReservationsAndPlacementChangesAreRejected() throws {
        let current = try manifest(replicas: 2, minimumAvailable: 1, maxUnavailable: 1)
        var desired = current
        desired.services[0].image = "local/web:v2"
        desired.services[0].update.maxSurge = 1
        let slots = replicas(service: "web", count: 2)
        let planner = try make(current: current, desired: desired, slots: slots)
        let wave = try planner.nextWave(observations: [:], eligibleNodes: [firstWorker, secondWorker], parallelism: 2)
        XCTAssertTrue(wave.workers.isEmpty)
        XCTAssertEqual(wave.held.map(\.reason), [.surgeReservationRequired, .surgeReservationRequired])
        desired.services[0].scheduling?.disruption = .init(minAvailable: 0)
        XCTAssertThrowsError(try make(current: current, desired: desired, slots: slots)) {
            XCTAssertEqual($0 as? ClusterRollingUpdatePlanner.Failure, .placementRequirementsChanged)
        }
    }

    private func make(
        current: HostwrightManifest, desired: HostwrightManifest, slots: [ClusterReplicaPlacement]
    ) throws -> ClusterRollingUpdatePlanner {
        try ClusterRollingUpdatePlanner(
            current: current, desired: desired, placements: ClusterPlacementMap(projectUUID: project, replicas: slots), controlNodeUUID: control
        )
    }

    private func replicas(service: String, count: Int) -> [ClusterReplicaPlacement] {
        (0..<count).map { .init(serviceName: service, replicaIndex: $0, nodeUUID: $0 == 0 ? firstWorker : secondWorker, epoch: 1) }
    }

    private func manifest(replicas: Int, minimumAvailable: Int, maxUnavailable: Int) throws -> HostwrightManifest {
        try ManifestValidator.validated("""
            version: 3
            project: demo
            services:
              web:
                image: local/web:v1
                replicas: \(replicas)
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
                probes:
                  liveness:
                    exec: ["/bin/true"]
                update:
                  strategy: rolling
                  maxSurge: 0
                  maxUnavailable: \(maxUnavailable)
                scheduling:
                  disruption:
                    minAvailable: \(minimumAvailable)
            """)
    }
}
