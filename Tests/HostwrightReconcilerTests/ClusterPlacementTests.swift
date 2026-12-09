import Foundation
import HostwrightManifest
import HostwrightReconciler
import HostwrightRuntime
import HostwrightScheduler
import XCTest

final class ClusterPlacementTests: XCTestCase {
    private let control = UUID()
    private let worker = UUID()
    private let project = UUID()

    func testPlacementMetadataMatchesTheAssignedRosterAndPreservesLegacyMaps() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let decoder = JSONDecoder()
        func metadata(_ node: UUID, name: String) throws -> ClusterPlacementMap.NodeMetadata {
            .init(try NodePlacementSnapshot(nodeID: node, capacity: ResourceVector(["cpu": 2]), allocation: .zero,
                architecture: "arm64", runtime: "linux-vm", provider: "apple-container-cli",
                labels: ["hostwright.io/node": name]))
        }
        let local = try metadata(control, name: "control")
        let remote = try metadata(worker, name: "worker")
        let legacy = ClusterPlacementMap(projectUUID: project, replicas: webAssignments)
        XCTAssertNil(try decoder.decode(ClusterPlacementMap.self, from: encoder.encode(legacy)).nodeMetadata)
        let placement = ClusterPlacementMap(projectUUID: project, replicas: webAssignments, nodeMetadata: [remote, local])
        let encoded = try encoder.encode(placement)
        XCTAssertEqual(try decoder.decode(ClusterPlacementMap.self, from: encoded), placement)
        let other = try metadata(UUID(), name: "other")
        for invalid in [[local], [local, local], [local, other]] {
            let malformed = ClusterPlacementMap(projectUUID: project, replicas: webAssignments, nodeMetadata: invalid)
            XCTAssertThrowsError(try decoder.decode(ClusterPlacementMap.self, from: encoder.encode(malformed)))
        }
    }

    func testScaleDownKeepsExactPlacementIDsAndDropsOnlyDepartingNodeMetadata() throws {
        let previous = try replicatedWebManifest()
        let local = ClusterPlacementMap.NodeMetadata(nodeUUID: control, labels: ["hostwright.io/node": "control"], taints: [])
        let remote = ClusterPlacementMap.NodeMetadata(nodeUUID: worker, labels: ["hostwright.io/node": "worker"], taints: [])
        let original = ClusterPlacementMap(projectUUID: project, replicas: webAssignments, nodeMetadata: [remote, local])

        XCTAssertNil(try original.scaleDown(from: previous, to: previous, controlNodeUUID: control))
        var reduced = previous
        reduced.services[0].replicas = 2
        let first = try XCTUnwrap(original.scaleDown(from: previous, to: reduced, controlNodeUUID: control))
        XCTAssertEqual(first.replicas, Array(original.replicas.prefix(2)))
        XCTAssertEqual(first.nodeMetadata, original.nodeMetadata)
        var smallest = reduced
        smallest.services[0].replicas = 1
        let second = try XCTUnwrap(first.scaleDown(from: reduced, to: smallest, controlNodeUUID: control))
        XCTAssertEqual(second.replicas, Array(original.replicas.prefix(1)))
        XCTAssertEqual(second.nodeMetadata, [local])
        XCTAssertEqual(second.replicas.map { $0.placementID(projectUUID: project) },
                       original.replicas.prefix(1).map { $0.placementID(projectUUID: project) })
    }

    func testScaleDownRefusesDriftUnsupportedCountsAndIncompleteOwnershipMap() throws {
        let previous = try replicatedWebManifest()
        let original = ClusterPlacementMap(projectUUID: project, replicas: webAssignments)
        for count in [0, 4] {
            var invalid = previous
            invalid.services[0].replicas = count
            XCTAssertThrowsError(try original.scaleDown(from: previous, to: invalid, controlNodeUUID: control))
        }
        var changed = previous
        changed.services[0].replicas = 2
        changed.services[0].image = "local/web:different"
        XCTAssertThrowsError(try original.scaleDown(from: previous, to: changed, controlNodeUUID: control))
        changed.services[0].image = previous.services[0].image
        let incomplete = ClusterPlacementMap(projectUUID: project, replicas: Array(original.replicas.dropLast()))
        XCTAssertThrowsError(try incomplete.scaleDown(from: previous, to: changed, controlNodeUUID: control))
    }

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

    func testSupersededStopSelectsOnlyMovedLocalReplicasAtANewerEpoch() throws {
        let manifest = try replicatedWebManifest()
        let source = ClusterPlacementMap(projectUUID: project, replicas: webAssignments)
        let former = try XCTUnwrap(source.replicas.first { $0.nodeUUID == worker })
        let retained = source.replicas.filter { $0 != former }
        let destination = UUID()

        func replacement(node: UUID, epoch: Int64, retained: [ClusterReplicaPlacement]) -> ClusterPlacementMap {
            ClusterPlacementMap(projectUUID: project, replicas: retained + [
                ClusterReplicaPlacement(serviceName: former.serviceName, replicaIndex: former.replicaIndex, nodeUUID: node, epoch: epoch)
            ])
        }

        XCTAssertEqual(try source.supersededLocalReplicas(
            replacedBy: replacement(node: destination, epoch: former.epoch + 1, retained: retained),
            manifest: manifest, source: worker, control: control
        ), [former])
        XCTAssertThrowsError(try source.supersededLocalReplicas(
            replacedBy: replacement(node: destination, epoch: former.epoch, retained: retained),
            manifest: manifest, source: worker, control: control
        ))
        XCTAssertThrowsError(try source.supersededLocalReplicas(
            replacedBy: replacement(node: worker, epoch: former.epoch + 1, retained: retained),
            manifest: manifest, source: worker, control: control
        ))
        let drifted = retained.map {
            ClusterReplicaPlacement(serviceName: $0.serviceName, replicaIndex: $0.replicaIndex, nodeUUID: $0.nodeUUID, epoch: $0.epoch + 1)
        }
        XCTAssertThrowsError(try source.supersededLocalReplicas(
            replacedBy: replacement(node: destination, epoch: former.epoch + 1, retained: drifted),
            manifest: manifest, source: worker, control: control
        ))
    }

    func testSupersededStopHoldsVolumesAndRetainedLocalDependencies() throws {
        let resources = HostwrightResources(
            requests: HostwrightResourceSet(cpus: 1, memory: "256MiB"),
            limits: HostwrightResourceSet(cpus: 1, memory: "256MiB")
        )
        let former = ClusterReplicaPlacement(serviceName: "db", replicaIndex: 0, nodeUUID: worker, epoch: 1)
        let replacement = ClusterReplicaPlacement(serviceName: "db", replicaIndex: 0, nodeUUID: control, epoch: 2)
        let volumeService = HostwrightService(
            name: "db", image: "local/db:latest", resources: resources,
            mounts: [HostwrightMountSpec(kind: .volume, source: "data", target: "/data")]
        )
        var volumeManifest = HostwrightManifest(version: 3, project: "demo", services: [volumeService])
        volumeManifest.volumes = ["data": HostwrightVolumeDeclaration(capacity: "512MiB")]
        XCTAssertThrowsError(try ClusterPlacementMap(projectUUID: project, replicas: [former]).supersededLocalReplicas(
            replacedBy: ClusterPlacementMap(projectUUID: project, replicas: [replacement]),
            manifest: volumeManifest, source: worker, control: control
        ))

        let dependencyManifest = try ManifestValidator.validated("""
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
            """)
        let retained = ClusterReplicaPlacement(serviceName: "web", replicaIndex: 0, nodeUUID: worker, epoch: 1)
        XCTAssertThrowsError(try ClusterPlacementMap(projectUUID: project, replicas: [former, retained]).supersededLocalReplicas(
            replacedBy: ClusterPlacementMap(projectUUID: project, replicas: [replacement, retained]),
            manifest: dependencyManifest, source: worker, control: control
        ))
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
        let resource = ObservedRuntimeService(
            identity: primary.identity, resourceIdentifier: primary.identity.managedResourceIdentifier, image: primary.image,
            lifecycleState: .running, healthState: .notConfigured, ports: primary.ports, mounts: primary.mounts
        )
        let oldOwnership = RuntimeOwnedResourceHint(
            resourceIdentifier: resource.resourceIdentifier, identity: resource.identity,
            identityVersion: RuntimeManagedResourceIdentity.currentVersion,
            ownership: RuntimeInventoryOwnershipEvidence(
                resourceUUID: formerPrimary.placementID(projectUUID: project), projectUUID: project.uuidString.lowercased(),
                resourceGeneration: 1, projectGeneration: 1, providerID: .appleContainerCLI, providerGeneration: 1,
                fencingToken: UUID().uuidString.lowercased()
            )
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
