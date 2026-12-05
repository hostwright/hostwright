import Foundation
import HostwrightManifest
import HostwrightReconciler
import XCTest

final class ClusterDisruptionPlannerTests: XCTestCase {
    private let control = UUID()
    private let worker = UUID()
    private let project = UUID()

    func testRolloutHoldsOtherNodesUntilReplacementCountsAsFresh() throws {
        let replicas = placements(for: "web")
        let first = replicas[0]
        let remaining = Array(replicas.dropFirst())
        let planner = try planner(replicas: replicas, mode: .rollout, manifest: manifest(budget: "minAvailable: 2", updateMaxUnavailable: 2))
        let ready = Set(replicas)

        let firstWave = try planner.nextWave(
            orderedCandidates: replicas, freshAvailable: ready, disruptionsInFlight: [], promotedReplacements: []
        )
        XCTAssertEqual(firstWave.admitted, [first])
        XCTAssertEqual(firstWave.held.map(\.replica), remaining)
        XCTAssertEqual(firstWave.held.map(\.minimumAvailable), [2, 2])

        let waiting = try planner.nextWave(
            orderedCandidates: remaining, freshAvailable: ready, disruptionsInFlight: [first], promotedReplacements: []
        )
        XCTAssertTrue(waiting.admitted.isEmpty)
        XCTAssertEqual(waiting.held.map(\.availableAfterDisruption), [1, 1])
        XCTAssertThrowsError(try planner.nextWave(
            orderedCandidates: remaining, freshAvailable: Set(remaining),
            disruptionsInFlight: [first], promotedReplacements: [first]
        )) {
            XCTAssertEqual($0 as? ClusterDisruptionPlanningError, .invalidAvailability)
        }

        let next = try planner.nextWave(
            orderedCandidates: remaining, freshAvailable: ready, disruptionsInFlight: [first], promotedReplacements: [first]
        )
        XCTAssertEqual(next.admitted, [replicas[1]])
        XCTAssertEqual(next.held.map(\.replica), [replicas[2]])
    }

    func testRollingFloorCanBeStricterThanManifestBudgetAndDoesNotBlockAnotherService() throws {
        let api = placements(for: "api")
        let web = placements(for: "web")
        let definition = try manifest(
            names: ["api", "web"], budget: "maxUnavailable: 2", updateMaxUnavailable: 1
        )
        let planner = try planner(replicas: api + web, mode: .rollout, manifest: definition)
        let ready = Set(api.dropFirst() + web)

        let wave = try planner.nextWave(
            orderedCandidates: [api[1], web[1], web[0]], freshAvailable: ready,
            disruptionsInFlight: [], promotedReplacements: []
        )
        XCTAssertEqual(wave.admitted, [web[1]])
        XCTAssertEqual(wave.held.map(\.replica), [api[1], web[0]])
        XCTAssertEqual(wave.held.map(\.minimumAvailable), [2, 2])
        XCTAssertEqual(wave.held.map(\.availableAfterDisruption), [1, 1])
    }

    func testPromotionCannotExemptAReplicaSelectedForDisruption() throws {
        let replicas = placements(for: "web")
        let planner = try planner(replicas: replicas, mode: .rollout, manifest: manifest(budget: "minAvailable: 2", updateMaxUnavailable: 2))
        XCTAssertThrowsError(try planner.nextWave(
            orderedCandidates: Array(replicas.prefix(2)), freshAvailable: Set(replicas),
            disruptionsInFlight: [], promotedReplacements: [replicas[0]]
        )) {
            XCTAssertEqual($0 as? ClusterDisruptionPlanningError, .invalidAvailability)
        }
    }

    func testDrainAppliesDeclaredMaxUnavailableToOnlySourceReplicas() throws {
        let replicas = placements(for: "web")
        let remote = replicas[0]
        let source = Array(replicas.dropFirst())
        let planner = try planner(
            replicas: replicas, mode: .drain(nodeUUID: worker),
            manifest: manifest(budget: "maxUnavailable: 1", updateMaxUnavailable: 0)
        )
        let wave = try planner.nextWave(
            orderedCandidates: source, freshAvailable: Set(replicas), disruptionsInFlight: [], promotedReplacements: []
        )
        XCTAssertEqual(wave.admitted, [replicas[1]])
        XCTAssertEqual(wave.held.map(\.replica), [replicas[2]])
        XCTAssertEqual(wave.held.map(\.minimumAvailable), [2])

        let waiting = try planner.nextWave(
            orderedCandidates: [replicas[2]], freshAvailable: Set(replicas),
            disruptionsInFlight: [replicas[1]], promotedReplacements: []
        )
        XCTAssertTrue(waiting.admitted.isEmpty)
        XCTAssertEqual(waiting.held.map(\.availableAfterDisruption), [1])

        XCTAssertThrowsError(try planner.nextWave(
            orderedCandidates: [remote], freshAvailable: Set(replicas), disruptionsInFlight: [], promotedReplacements: []
        )) {
            XCTAssertEqual($0 as? ClusterDisruptionPlanningError, .invalidAvailability)
        }
    }

    func testDrainRefusesNodeBoundStorageAndRolloutRejectsStalePlacementEvidence() throws {
        var stateful = try manifest(budget: "minAvailable: 0", updateMaxUnavailable: 1)
        stateful.volumes = ["data": HostwrightVolumeDeclaration(capacity: "512MiB")]
        stateful.services[0].mounts = [HostwrightMountSpec(kind: .volume, source: "data", target: "/data")]
        let replicas = (0..<3).map {
            ClusterReplicaPlacement(serviceName: "web", replicaIndex: $0, nodeUUID: worker, epoch: 2)
        }
        let drain = try planner(replicas: replicas, mode: .drain(nodeUUID: worker), manifest: stateful)
        XCTAssertThrowsError(try drain.nextWave(
            orderedCandidates: [replicas[0]], freshAvailable: Set(replicas), disruptionsInFlight: [], promotedReplacements: []
        )) {
            XCTAssertEqual($0 as? ClusterDisruptionPlanningError, .statefulDrainBlocked(["web"]))
        }

        let rollout = try planner(replicas: replicas, mode: .rollout, manifest: stateful)
        let stale = ClusterReplicaPlacement(serviceName: "web", replicaIndex: 0, nodeUUID: worker, epoch: 1)
        XCTAssertThrowsError(try rollout.nextWave(
            orderedCandidates: [replicas[1]], freshAvailable: Set(replicas.dropFirst()).union([stale]),
            disruptionsInFlight: [], promotedReplacements: [stale]
        )) {
            XCTAssertEqual($0 as? ClusterDisruptionPlanningError, .invalidAvailability)
        }
    }

    func testDrainRefusesServiceWithWorkerSecretAndAdmitsStatelessService() throws {
        var definition = try manifest(names: ["api", "web"], budget: "minAvailable: 0", updateMaxUnavailable: 1)
        let api = try XCTUnwrap(definition.services.firstIndex { $0.name == "api" })
        definition.services[api].secretEnv["API_TOKEN"] = try .init(service: "hostwright.api", account: "api-token")
        let protected = placements(for: "api")[1]
        let stateless = placements(for: "web")[1]
        let drain = try planner(replicas: placements(for: "api") + placements(for: "web"),
                                mode: .drain(nodeUUID: worker), manifest: definition)
        XCTAssertThrowsError(try drain.nextWave(
            orderedCandidates: [stateless, protected], freshAvailable: [], disruptionsInFlight: [], promotedReplacements: []
        )) {
            XCTAssertEqual($0 as? ClusterDisruptionPlanningError, .statefulDrainBlocked(["api"]))
        }
        let wave = try drain.nextWave(
            orderedCandidates: [stateless], freshAvailable: [], disruptionsInFlight: [], promotedReplacements: []
        )
        XCTAssertEqual(wave.admitted, [stateless])
        XCTAssertTrue(wave.held.isEmpty)
    }

    private func placements(for service: String) -> [ClusterReplicaPlacement] {
        [control, worker, worker].enumerated().map { replica in
            ClusterReplicaPlacement(serviceName: service, replicaIndex: replica.offset, nodeUUID: replica.element, epoch: 2)
        }
    }

    private func planner(
        replicas: [ClusterReplicaPlacement], mode: ClusterDisruptionMode, manifest: HostwrightManifest
    ) throws -> ClusterDisruptionPlanner {
        try ClusterDisruptionPlanner(
            manifest: manifest, placements: ClusterPlacementMap(projectUUID: project, replicas: replicas),
            controlNodeUUID: control, mode: mode
        )
    }

    private func manifest(
        names: [String] = ["web"], budget: String, updateMaxUnavailable: Int
    ) throws -> HostwrightManifest {
        let services = names.map { name in
            """
              \(name):
                image: local/\(name):latest
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
                replicas: 3
                update:
                  strategy: rolling
                  maxSurge: 1
                  maxUnavailable: \(updateMaxUnavailable)
                  progressDeadline: 45s
                scheduling:
                  disruption:
                    \(budget)
            """
        }.joined(separator: "\n")
        return try ManifestValidator.validated("version: 3\nproject: demo\nservices:\n" + services + "\n")
    }
}
