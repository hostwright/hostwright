import Foundation
import HostwrightManifest
import HostwrightReconciler
import HostwrightState
import XCTest

final class ClusterReplicaActionGraphTests: XCTestCase {
    func testColdStartAndTeardownKeepTheSamePlacementWavesOnResume() throws {
        let fixture = try Fixture()
        let graph = try fixture.graph()
        let reordered = try fixture.graph(reversed: true)

        for (direction, sequence) in [
            (ClusterOperationDirection.start, [fixture.db, fixture.api, fixture.web]),
            (ClusterOperationDirection.teardown, [fixture.web, fixture.api, fixture.db])
        ] {
            var completed = Set<ClusterReplicaPlacement>()
            for replica in sequence {
                XCTAssertEqual(try graph.readyReplicas(direction: direction, completed: completed), [replica])
                XCTAssertEqual(try reordered.readyReplicas(direction: direction, completed: completed), [replica])
                XCTAssertTrue(try graph.readyReplicas(direction: direction, completed: completed, inFlight: [replica]).isEmpty)
                completed.insert(replica)
            }
            XCTAssertTrue(try graph.readyReplicas(direction: direction, completed: completed).isEmpty)
        }

        let stale = ClusterReplicaPlacement(serviceName: "db", replicaIndex: 0, nodeUUID: fixture.control, epoch: 1)
        XCTAssertThrowsError(try graph.readyReplicas(direction: .start, completed: [stale])) {
            XCTAssertEqual($0 as? ClusterPlanCommitmentError, .invalidDependencies)
        }
        XCTAssertThrowsError(try graph.readyReplicas(direction: .start, completed: [fixture.db], inFlight: [fixture.db]))
    }

    func testDownScheduleBindsReverseReplicaWavesAcrossReturningNode() throws {
        let fixture = try Fixture()
        let schedule = try fixture.graph().downReplicaSchedule()
        let reversed = try fixture.graph(reversed: true).downReplicaSchedule()
        XCTAssertEqual(schedule, reversed)
        XCTAssertEqual(try schedule.sha256(), try reversed.sha256())
        XCTAssertEqual(schedule.waves.map { $0.map(\.nodeUUID) }, [[fixture.control], [fixture.worker], [fixture.control]])
        XCTAssertEqual(schedule.waves.flatMap { $0.map { $0.placementID.uuidString.lowercased() } },
                       [fixture.web, fixture.api, fixture.db].map { $0.placementID(projectUUID: fixture.project) })

        let encoded = try JSONEncoder().encode(schedule)
        let reopened = try JSONDecoder().decode(ClusterDownReplicaSchedule.self, from: encoded)
        let inputs = try ClusterAssignmentRecoveryInputs(
            canonicalManifest: ManifestCanonicalEncoder.encode(fixture.manifest),
            canonicalPlacementMapJSON: String(decoding: JSONEncoder().encode(fixture.placements), as: UTF8.self)
        )
        let nodes: Set<UUID> = [fixture.control, fixture.worker]
        XCTAssertNoThrow(try reopened.requireMatchingPlacements(in: inputs, project: fixture.project, nodes: nodes))
        XCTAssertThrowsError(try reopened.requireMatchingPlacements(in: inputs, project: fixture.project, nodes: [fixture.control]))
        XCTAssertThrowsError(try ClusterDownReplicaSchedule(projectUUID: fixture.project, waves: schedule.waves + schedule.waves))

        var waves = schedule.waves
        let exact = waves[0][0]
        waves[0] = [try ClusterOwnershipPlacement(nodeUUID: exact.nodeUUID, placementID: exact.placementID, epoch: exact.epoch + 1)]
        let refenced = try ClusterDownReplicaSchedule(projectUUID: fixture.project, waves: waves)
        XCTAssertNotEqual(try refenced.sha256(), try reopened.sha256())
        XCTAssertThrowsError(try refenced.requireMatchingPlacements(in: inputs, project: fixture.project, nodes: nodes))
    }

    func testRemoteGateRequiresExactOperationPlacementAndAssignmentGeneration() throws {
        let fixture = try Fixture()
        let graph = try fixture.graph()
        let operation = UUID()
        let readyGates = try graph.lifecycleGates(
            for: fixture.control, projectUUID: fixture.project, generations: fixture.generations, direction: .start
        )
        XCTAssertEqual(readyGates.count, 1)
        let ready = try XCTUnwrap(readyGates.first)
        XCTAssertEqual(ready.waitingPlacementID.uuidString.lowercased(), fixture.web.placementID(projectUUID: fixture.project))
        XCTAssertEqual(ready.required.nodeUUID, fixture.worker)
        XCTAssertEqual(ready.required.projectUUID, fixture.project)
        XCTAssertEqual(ready.required.placementID.uuidString.lowercased(), fixture.api.placementID(projectUUID: fixture.project))
        XCTAssertEqual(ready.required.placementEpoch, fixture.api.epoch)
        XCTAssertEqual(ready.required.assignmentGeneration, fixture.generations[fixture.worker])
        XCTAssertEqual(ready.condition, .ready)

        let resource = UUID()
        let verified = ClusterDependencyFact(
            clusterOperationUUID: operation, target: ready.required, sequence: 1, state: .ready,
            observedAtMilliseconds: 100, resourceUUID: resource, restartVerified: nil
        )
        XCTAssertTrue(try ready.matches(verified, operationUUID: operation))
        XCTAssertFalse(try ready.matches(verified, operationUUID: UUID()))
        let differentCoordinates: [(Int64, Int64)] = [
            (ready.required.placementEpoch + 1, ready.required.assignmentGeneration),
            (ready.required.placementEpoch, ready.required.assignmentGeneration + 1)
        ]
        for (epoch, generation) in differentCoordinates {
            let staleTarget = try ClusterDependencyTarget(
                projectUUID: ready.required.projectUUID, nodeUUID: ready.required.nodeUUID, placementID: ready.required.placementID,
                placementEpoch: epoch, assignmentGeneration: generation
            )
            let stale = ClusterDependencyFact(
                clusterOperationUUID: operation, target: staleTarget, sequence: 1, state: .ready,
                observedAtMilliseconds: 100, resourceUUID: resource, restartVerified: nil
            )
            XCTAssertFalse(try ready.matches(stale, operationUUID: operation))
        }
        let unavailable = ClusterDependencyFact(
            clusterOperationUUID: operation, target: ready.required, sequence: 2, state: .unavailable,
            observedAtMilliseconds: 101, resourceUUID: nil, restartVerified: nil
        )
        XCTAssertFalse(try ready.matches(unavailable, operationUUID: operation))

        let teardown = try graph.lifecycleGates(
            for: fixture.control, projectUUID: fixture.project, generations: fixture.generations,
            direction: .teardown, requireRemoteRemoval: true
        )
        XCTAssertEqual(teardown.map(\.condition), [.removed, .stopped])
        XCTAssertTrue(teardown.allSatisfy {
            $0.waitingPlacementID.uuidString.lowercased() == fixture.db.placementID(projectUUID: fixture.project)
                && $0.required == ready.required
        })
        XCTAssertThrowsError(try graph.lifecycleGates(
            for: fixture.control, projectUUID: UUID(), generations: fixture.generations, direction: .start
        ))
        XCTAssertThrowsError(try graph.lifecycleGates(
            for: fixture.control, projectUUID: fixture.project, generations: [fixture.control: 3], direction: .start
        ))
    }

    func testCommitmentBindsStaticEdgesAndGenerationsInCanonicalOrder() throws {
        let fixture = try Fixture()
        let graph = try fixture.graph()
        let plans = try fixture.nodePlans()
        let slices = try [fixture.control, fixture.worker].map {
            try ManifestRuntimeMapper.mapClusterSlice(fixture.manifest, placements: fixture.placements, nodeUUID: $0)
        }
        let commitment = try ClusterPlanCommitment(nodePlans: plans, slices: slices)
        let reorderedEdges = commitment.crossNodeDependencyEdges.reversed()
        let rebuilt = try ClusterPlanCommitment(nodePlans: Array(plans.reversed()), crossNodeDependencyEdges: Array(reorderedEdges))
        XCTAssertEqual(commitment, rebuilt)
        XCTAssertEqual(commitment.crossNodeDependencyEdges.count, 2)
        try graph.requireMatchingCommitment(commitment)
        try commitment.requireConfirmation(rebuilt.clusterPlanSHA256)

        let encoded = try JSONEncoder().encode(commitment)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["clusterPlanSHA256", "crossNodeDependencyEdges", "nodePlans"])
        XCTAssertEqual(try JSONDecoder().decode(ClusterPlanCommitment.self, from: encoded), commitment)
        XCTAssertEqual(commitment.clusterPlanSHA256, "6d0733d59d91d8e4572276da057dec663080692df415952443c8b0586ff0b9ad")

        let changedGeneration = try ClusterNodePlanReference(
            nodeUUID: fixture.worker, assignmentGeneration: 13, nodePlanSHA256: plans[1].nodePlanSHA256
        )
        let changed = try ClusterPlanCommitment(
            nodePlans: [plans[0], changedGeneration], crossNodeDependencyEdges: commitment.crossNodeDependencyEdges
        )
        XCTAssertThrowsError(try changed.requireConfirmation(commitment.clusterPlanSHA256)) {
            XCTAssertEqual($0 as? ClusterPlanCommitmentError, .confirmationMismatch)
        }
        let missing = try ClusterPlanCommitment(nodePlans: plans, crossNodeDependencyEdges: [commitment.crossNodeDependencyEdges[0]])
        XCTAssertThrowsError(try graph.requireMatchingCommitment(missing)) {
            XCTAssertEqual($0 as? ClusterPlanCommitmentError, .confirmationMismatch)
        }
    }

    func testGraphRefusesDependencyCycleBeforeProducingActions() throws {
        let fixture = try Fixture()
        var manifest = fixture.manifest
        let database = try XCTUnwrap(manifest.services.firstIndex { $0.name == "db" })
        manifest.services[database].dependsOn = ["web": .ready]
        XCTAssertThrowsError(try ClusterReplicaActionGraph(
            manifest: manifest, placements: fixture.placements, controlNodeUUID: fixture.control
        )) {
            XCTAssertEqual($0 as? ClusterPlanCommitmentError, .invalidDependencies)
        }
    }

    private struct Fixture {
        let project: UUID
        let control: UUID
        let worker: UUID
        let db: ClusterReplicaPlacement
        let api: ClusterReplicaPlacement
        let web: ClusterReplicaPlacement
        let manifest: HostwrightManifest

        init() throws {
            project = try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-000000000001"))
            control = try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-000000000002"))
            worker = try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-000000000003"))
            db = ClusterReplicaPlacement(serviceName: "db", replicaIndex: 0, nodeUUID: control, epoch: 2)
            api = ClusterReplicaPlacement(serviceName: "api", replicaIndex: 0, nodeUUID: worker, epoch: 4)
            web = ClusterReplicaPlacement(serviceName: "web", replicaIndex: 0, nodeUUID: control, epoch: 6)
            manifest = try ManifestValidator.validated(
                """
                version: 3
                project: demo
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
                    dependsOn:
                      db: ready
                  web:
                    image: local/web:latest
                    resources:
                      requests: {cpus: 1, memory: 256MiB}
                      limits: {cpus: 1, memory: 256MiB}
                    dependsOn:
                      api: ready
                """
            )
        }

        var generations: [UUID: Int64] { [control: 3, worker: 12] }
        var placements: ClusterPlacementMap { ClusterPlacementMap(projectUUID: project, replicas: [db, api, web]) }

        func graph(reversed: Bool = false) throws -> ClusterReplicaActionGraph {
            var definition = manifest
            if reversed { definition.services.reverse() }
            let map = reversed ? ClusterPlacementMap(projectUUID: project, replicas: [web, api, db]) : placements
            return try ClusterReplicaActionGraph(manifest: definition, placements: map, controlNodeUUID: control)
        }

        func nodePlans() throws -> [ClusterNodePlanReference] {
            try [
                ClusterNodePlanReference(nodeUUID: control, assignmentGeneration: 3, nodePlanSHA256: String(repeating: "a", count: 64)),
                ClusterNodePlanReference(nodeUUID: worker, assignmentGeneration: 12, nodePlanSHA256: String(repeating: "b", count: 64))
            ]
        }
    }
}
