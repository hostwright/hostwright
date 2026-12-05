import Foundation
import HostwrightManifest
import HostwrightReconciler
import HostwrightRuntime
import XCTest

final class ClusterPlacementTests: XCTestCase {
    private let control = UUID()
    private let worker = UUID()
    private let project = UUID()

    func testWorkerPlansUseTheirAssignedGlobalReplicaIndexes() throws {
        let manifest = try replicatedWebManifest()
        let assignments = webAssignments
        let placementMap = ClusterPlacementMap(projectUUID: project, replicas: assignments)
        let planner = try MultiServiceReconciliationPlanner()
        let observed = ObservedRuntimeState(projectName: "demo", services: [])

        for (node, indexes) in [(control, [0, 2]), (worker, [1])] {
            let slice = try ManifestRuntimeMapper.mapClusterSlice(manifest, placements: placementMap, nodeUUID: node)
            XCTAssertEqual(slice.mapping.desiredState.services.map(\.replicaIndex), indexes)
            let plan = try planner.plan(placement: slice, observed: observed)
            let creations = plan.nodes.filter { $0.action == .create }
            XCTAssertEqual(creations.compactMap { $0.desiredService?.replicaIndex }.sorted(), indexes)
            XCTAssertEqual(
                Set(creations.compactMap { $0.clusterPlacement?.placementID.uuidString.lowercased() }),
                Set(slice.replicas.map { $0.placementID(projectUUID: project) })
            )
            XCTAssertTrue(creations.allSatisfy { $0.clusterPlacement?.nodeUUID == node })
            for creation in creations {
                let desired = try XCTUnwrap(creation.desiredService)
                let placement = try XCTUnwrap(creation.clusterPlacement)
                let assigned = try XCTUnwrap(slice.replicas.first { $0.replicaIndex == desired.replicaIndex })
                XCTAssertEqual(placement.epoch, assigned.epoch)
            }
        }
        let local = ManifestRuntimeMapper.map(manifest)
        let workerSlice = try ManifestRuntimeMapper.mapClusterSlice(manifest, placements: placementMap, nodeUUID: worker)
        XCTAssertThrowsError(try planner.plan(placement: workerSlice.projecting(local.desiredState), observed: observed)) {
            XCTAssertEqual($0 as? MultiServiceReconciliationError, .invalidReplicaSet("web"))
        }

        let extraReplica = try XCTUnwrap(local.desiredState.services.first { $0.replicaIndex == 0 })
        let contaminated = workerSlice.projecting(DesiredRuntimeState(
            projectName: workerSlice.mapping.desiredState.projectName,
            services: workerSlice.mapping.desiredState.services + [extraReplica]
        ))
        XCTAssertThrowsError(try planner.plan(placement: contaminated, observed: observed)) {
            XCTAssertEqual($0 as? MultiServiceReconciliationError, .invalidReplicaSet("web"))
        }

        let unassigned = ClusterReplicaPlacement(serviceName: "web", replicaIndex: 3, nodeUUID: worker, epoch: 4)
        let invalid = ClusterPlacementMap(projectUUID: project, replicas: [assignments[0], unassigned, assignments[2]])
        XCTAssertThrowsError(try ManifestRuntimeMapper.mapClusterSlice(manifest, placements: invalid, nodeUUID: worker)) {
            XCTAssertEqual($0 as? ClusterPlacementError, .invalidReplicaSet("web"))
        }

        let invalidEpoch = ClusterReplicaPlacement(serviceName: "web", replicaIndex: 1, nodeUUID: worker, epoch: 0)
        let invalidMap = ClusterPlacementMap(projectUUID: project, replicas: [assignments[0], invalidEpoch, assignments[2]])
        XCTAssertThrowsError(try ManifestRuntimeMapper.mapClusterSlice(manifest, placements: invalidMap, nodeUUID: worker)) {
            XCTAssertEqual($0 as? ClusterPlacementError, .invalidPlacementEpoch(serviceName: "web", replicaIndex: 1))
        }

        let earlier = ClusterReplicaPlacement(serviceName: "web", replicaIndex: 1, nodeUUID: worker, epoch: 3)
        let earlierMap = ClusterPlacementMap(projectUUID: project, replicas: [assignments[0], earlier, assignments[2]])
        let previous = try ManifestRuntimeMapper.mapClusterSlice(manifest, placements: earlierMap, nodeUUID: worker)
        XCTAssertThrowsError(try planner.plan(placement: workerSlice, observed: observed, previousPlacement: previous)) {
            XCTAssertEqual($0 as? MultiServiceReconciliationError, .clusterPlacementScopeMismatch)
        }
    }

    func testStandalonePlanMatchesExistingReplicaWaves() throws {
        let manifest = try replicatedWebManifest()
        let planner = try MultiServiceReconciliationPlanner()
        let observed = ObservedRuntimeState(projectName: "demo", services: [])
        let local = ManifestRuntimeMapper.map(manifest)
        XCTAssertEqual(local.desiredState.services.map(\.replicaIndex), [0, 1, 2])
        let standalone = try planner.plan(desired: local.desiredState, observed: observed)
        XCTAssertEqual(
            standalone.waves.map { $0.nodes.map(\.key) },
            [
                [
                    "create-hostwright-v2-demo-web-4701a2641585090b7ecf29c406b4febd",
                    "create-hostwright-v2-demo-web-89323f639eb79dd0d07facd24eaaf7a8",
                    "create-hostwright-v2-demo-web-bed1d3cde7187a51955c986c469380c3"
                ],
                [
                    "start-hostwright-v2-demo-web-4701a2641585090b7ecf29c406b4febd",
                    "start-hostwright-v2-demo-web-89323f639eb79dd0d07facd24eaaf7a8",
                    "start-hostwright-v2-demo-web-bed1d3cde7187a51955c986c469380c3"
                ]
            ]
        )
        XCTAssertEqual(standalone.waves[1].nodes.map(\.dependencies), standalone.waves[0].nodes.map { [$0.key] })
        XCTAssertTrue(standalone.nodes.allSatisfy { $0.clusterPlacement == nil })
    }

    func testClusterPlanLeavesOwnedObservationOutsideTheAssignedSliceUntouched() throws {
        let manifest = try replicatedWebManifest()
        let formerPrimary = ClusterReplicaPlacement(serviceName: "web", replicaIndex: 0, nodeUUID: worker, epoch: 1)
        let movedPrimary = ClusterReplicaPlacement(serviceName: "web", replicaIndex: 0, nodeUUID: control, epoch: 2)
        let assignments = webAssignments.filter { $0.replicaIndex != 0 }
        let workerSlice = try ManifestRuntimeMapper.mapClusterSlice(
            manifest, placements: ClusterPlacementMap(projectUUID: project, replicas: assignments + [movedPrimary]), nodeUUID: worker
        )
        let local = ManifestRuntimeMapper.map(manifest)
        let planner = try MultiServiceReconciliationPlanner()
        let primary = try XCTUnwrap(local.desiredState.services.first)
        let evidence = RuntimeInventoryOwnershipEvidence(
            resourceUUID: formerPrimary.placementID(projectUUID: project), projectUUID: project.uuidString.lowercased(),
            resourceGeneration: 1, projectGeneration: 1, providerID: .appleContainerCLI, providerGeneration: 1,
            fencingToken: UUID().uuidString.lowercased()
        )
        func observation(ownership: RuntimeInventoryOwnershipEvidence?) -> ObservedRuntimeService {
            ObservedRuntimeService(
                identity: primary.identity, resourceIdentifier: primary.identity.managedResourceIdentifier, image: primary.image,
                lifecycleState: .running, healthState: .notConfigured, ports: primary.ports, mounts: primary.mounts, ownership: ownership
            )
        }
        let resource = observation(ownership: evidence)
        let oldOwnership = RuntimeOwnedResourceHint(
            resourceIdentifier: resource.resourceIdentifier, identity: resource.identity,
            identityVersion: RuntimeManagedResourceIdentity.currentVersion, ownership: evidence
        )
        let desired = workerSlice.mapping.desiredState
        let current = workerSlice.projecting(DesiredRuntimeState(
            projectName: desired.projectName, networks: desired.networks, services: desired.services,
            ownedResourceHints: [oldOwnership]
        ))
        let observed = ObservedRuntimeState(projectName: "demo", services: [resource])
        let scoped = try planner.plan(placement: current, observed: observed)
        XCTAssertEqual(scoped.untouchedObservedResourceIdentifiers, [resource.resourceIdentifier])
        XCTAssertFalse(scoped.nodes.contains { $0.identity == resource.identity })

        let previous = try ManifestRuntimeMapper.mapClusterSlice(
            manifest, placements: ClusterPlacementMap(projectUUID: project, replicas: assignments + [formerPrimary]), nodeUUID: worker
        )
        let explicit = try planner.plan(placement: current, observed: observed, previousPlacement: previous)
        let removed = try XCTUnwrap(explicit.nodes.first { $0.identity == resource.identity && $0.action == .delete })
        XCTAssertEqual(removed.clusterPlacement?.placementID.uuidString.lowercased(), formerPrimary.placementID(projectUUID: project))
        XCTAssertEqual(removed.clusterPlacement?.epoch, 1)

        let replacement = RuntimeInventoryOwnershipEvidence(
            resourceUUID: movedPrimary.placementID(projectUUID: project), projectUUID: evidence.projectUUID,
            resourceGeneration: evidence.resourceGeneration, projectGeneration: evidence.projectGeneration,
            providerID: evidence.providerID, providerGeneration: evidence.providerGeneration, fencingToken: evidence.fencingToken
        )
        let refenced = RuntimeInventoryOwnershipEvidence(
            resourceUUID: evidence.resourceUUID, projectUUID: evidence.projectUUID,
            resourceGeneration: evidence.resourceGeneration + 1, projectGeneration: evidence.projectGeneration,
            providerID: evidence.providerID, providerGeneration: evidence.providerGeneration, fencingToken: evidence.fencingToken
        )
        for mismatch in [nil, replacement, refenced] {
            let mismatched = ObservedRuntimeState(projectName: "demo", services: [observation(ownership: mismatch)])
            XCTAssertThrowsError(try planner.plan(placement: current, observed: mismatched, previousPlacement: previous)) {
                XCTAssertEqual($0 as? MultiServiceReconciliationError, .ownershipRequired(resource.resourceIdentifier))
            }
        }
    }

    func testClusterScaleDownRetirementLeavesTheOtherReplicaRunning() throws {
        let before = try replicatedWebManifest()
        var smaller = before
        smaller.services[0].replicas = 2
        let original = webAssignments.map {
            ClusterReplicaPlacement(serviceName: $0.serviceName, replicaIndex: $0.replicaIndex, nodeUUID: worker, epoch: $0.epoch)
        }
        let beforeSlice = try ManifestRuntimeMapper.mapClusterSlice(
            before, placements: ClusterPlacementMap(projectUUID: project, replicas: original), nodeUUID: worker
        )
        let afterSlice = try ManifestRuntimeMapper.mapClusterSlice(
            smaller, placements: ClusterPlacementMap(projectUUID: project, replicas: original.filter { $0.replicaIndex < 2 }), nodeUUID: worker
        )
        let services = beforeSlice.mapping.desiredState.services
        let hints = try services.map { service in
            let replica = try XCTUnwrap(original.first { $0.replicaIndex == service.replicaIndex })
            return RuntimeOwnedResourceHint(
                resourceIdentifier: service.identity.managedResourceIdentifier, identity: service.identity,
                identityVersion: RuntimeManagedResourceIdentity.currentVersion, ownership: RuntimeInventoryOwnershipEvidence(
                    resourceUUID: replica.placementID(projectUUID: project), projectUUID: project.uuidString.lowercased(),
                    resourceGeneration: 1, projectGeneration: 1, providerID: .appleContainerCLI, providerGeneration: 1,
                    fencingToken: UUID().uuidString.lowercased()
                )
            )
        }
        let inventory = zip(services, hints).map { service, hint in
            ObservedRuntimeService(
                identity: service.identity, resourceIdentifier: hint.resourceIdentifier, image: service.image,
                lifecycleState: .running, healthState: .notConfigured, ports: service.ports, mounts: service.mounts, ownership: hint.ownership
            )
        }
        let current = afterSlice.projecting(DesiredRuntimeState(
            projectName: "demo", services: afterSlice.mapping.desiredState.services, ownedResourceHints: hints
        ))
        let plan = try MultiServiceReconciliationPlanner().plan(
            placement: current, observed: ObservedRuntimeState(projectName: "demo", services: inventory), previousPlacement: beforeSlice
        )

        let retiring = try XCTUnwrap(original.first { $0.replicaIndex == 2 })
        XCTAssertEqual(plan.nodes.map(\.action), [.stop, .delete])
        XCTAssertTrue(plan.nodes.allSatisfy {
            $0.clusterPlacement?.placementID.uuidString.lowercased() == retiring.placementID(projectUUID: project)
        })
    }

    func testRemoteDependenciesBindPlacementAndCondition() throws {
        let manifest = try ManifestValidator.validated(
            """
            version: 3
            project: demo
            services:
              db:
                image: local/db:latest
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
              web:
                image: local/web:latest
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
                dependsOn:
                  db: ready
            """
        )
        let database = ClusterReplicaPlacement(serviceName: "db", replicaIndex: 0, nodeUUID: control, epoch: 1)
        let web = ClusterReplicaPlacement(serviceName: "web", replicaIndex: 0, nodeUUID: worker, epoch: 2)
        let slice = try ManifestRuntimeMapper.mapClusterSlice(
            manifest, placements: ClusterPlacementMap(projectUUID: project, replicas: [database, web]), nodeUUID: worker
        )
        XCTAssertEqual(slice.remoteDependencies.count, 1)
        XCTAssertEqual(slice.remoteDependencies.first?.requiredReplica, database)
        XCTAssertEqual(slice.remoteDependencies.first?.condition, .ready)
        XCTAssertEqual(slice.remoteDependencies.first?.dependent.serviceName, "web")

        let relocated = ClusterReplicaPlacement(serviceName: "db", replicaIndex: 0, nodeUUID: worker, epoch: 2)
        XCTAssertNotEqual(relocated.placementID(projectUUID: project), database.placementID(projectUUID: project))
        let planner = try MultiServiceReconciliationPlanner()
        let observed = ObservedRuntimeState(projectName: "demo", services: [])
        XCTAssertThrowsError(try planner.plan(placement: slice, observed: observed)) {
            XCTAssertEqual(
                $0 as? MultiServiceReconciliationError,
                .remoteDependenciesRequireClusterExecution(slice.remoteDependencies)
            )
        }
        let plan = try planner.plan(placement: slice, observed: observed, remoteDependencyExecution: true)
        XCTAssertEqual(plan.nodes.filter { $0.action == .create }.compactMap { $0.desiredService?.logicalServiceName }, ["web"])
    }

    func testWorkerRejectsHostBindAndSplitVolumePlacement() throws {
        let resources = HostwrightResources(
            requests: HostwrightResourceSet(cpus: 1, memory: "256MiB"),
            limits: HostwrightResourceSet(cpus: 1, memory: "256MiB")
        )
        let bindService = HostwrightService(
            name: "web", image: "local/web:latest", resources: resources,
            mounts: [HostwrightMountSpec(kind: .bind, source: "./data", target: "/data")]
        )
        let bindManifest = HostwrightManifest(version: 3, project: "demo", services: [bindService])
        let assignedToWorker = ClusterPlacementMap(projectUUID: project, replicas: [
            ClusterReplicaPlacement(serviceName: "web", replicaIndex: 0, nodeUUID: worker, epoch: 1)
        ])
        XCTAssertThrowsError(try ManifestRuntimeMapper.mapClusterSlice(
            bindManifest, placements: assignedToWorker, nodeUUID: worker, controlNodeUUID: control
        )) {
            XCTAssertEqual($0 as? ClusterPlacementError, .controlHostRequired(
                serviceName: "web", capabilities: ["control-host-bind-mount"]
            ))
        }

        func mountedService(_ name: String) -> HostwrightService {
            HostwrightService(
                name: name, image: "local/\(name):latest", resources: resources,
                mounts: [HostwrightMountSpec(kind: .volume, source: "data", target: "/data")]
            )
        }
        var volumeManifest = HostwrightManifest(
            version: 3, project: "demo", services: [mountedService("db"), mountedService("web")]
        )
        volumeManifest.volumes = ["data": HostwrightVolumeDeclaration(capacity: "512MiB")]
        let db = ClusterReplicaPlacement(serviceName: "db", replicaIndex: 0, nodeUUID: control, epoch: 1)
        let web = ClusterReplicaPlacement(serviceName: "web", replicaIndex: 0, nodeUUID: worker, epoch: 1)
        let split = ClusterPlacementMap(projectUUID: project, replicas: [db, web])
        XCTAssertThrowsError(try ManifestRuntimeMapper.mapClusterSlice(
            volumeManifest, placements: split, nodeUUID: worker, controlNodeUUID: control
        )) {
            XCTAssertEqual($0 as? ClusterPlacementError, .volumeCoLocationRequired(volumes: ["data"]))
        }
        let moved = ClusterReplicaPlacement(serviceName: "web", replicaIndex: 0, nodeUUID: control, epoch: 2)
        let colocated = ClusterPlacementMap(projectUUID: project, replicas: [db, moved])
        XCTAssertEqual(try colocated.volumeBindings(for: volumeManifest), ["data": control])
    }

    private func replicatedWebManifest() throws -> HostwrightManifest {
        try ManifestValidator.validated(
            """
            version: 3
            project: demo
            services:
              web:
                image: local/web:latest
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
                replicas: 3
            """
        )
    }

    private var webAssignments: [ClusterReplicaPlacement] {
        [
            ClusterReplicaPlacement(serviceName: "web", replicaIndex: 2, nodeUUID: control, epoch: 1),
            ClusterReplicaPlacement(serviceName: "web", replicaIndex: 1, nodeUUID: worker, epoch: 4),
            ClusterReplicaPlacement(serviceName: "web", replicaIndex: 0, nodeUUID: control, epoch: 1)
        ]
    }
}
