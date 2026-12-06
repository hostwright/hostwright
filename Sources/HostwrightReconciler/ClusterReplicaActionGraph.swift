import Foundation
import HostwrightManifest
import HostwrightRuntime
import HostwrightState

public struct ClusterReplicaActionGraph: Sendable {
    public typealias Direction = ClusterOperationDirection

    public let projectUUID: UUID
    public let replicas: [ClusterReplicaPlacement]
    public let dependencies: Set<ClusterPlanDependencyEdge>
    private let byDependent: [ClusterReplicaPlacement: Set<ClusterReplicaPlacement>]
    private let byPrerequisite: [ClusterReplicaPlacement: Set<ClusterReplicaPlacement>]

    public init(manifest: HostwrightManifest, placements: ClusterPlacementMap, controlNodeUUID: UUID) throws {
        try placements.validate(manifest: manifest, nodeUUID: controlNodeUUID, controlNodeUUID: controlNodeUUID)
        let groups = Dictionary(grouping: placements.replicas, by: \.serviceName)
        var edges = Set<ClusterPlanDependencyEdge>()
        var prerequisites: [ClusterReplicaPlacement: Set<ClusterReplicaPlacement>] = [:]
        var dependents: [ClusterReplicaPlacement: Set<ClusterReplicaPlacement>] = [:]
        for service in manifest.services where !service.dependsOn.isEmpty {
            for (requiredService, condition) in service.dependsOn {
                guard let required = groups[requiredService],
                      let runtimeCondition = RuntimeDependencyCondition(rawValue: condition.rawValue) else {
                    throw ClusterPlanCommitmentError.invalidDependencies
                }
                for dependent in groups[service.name, default: []] {
                    for prerequisite in required {
                        guard dependent != prerequisite, edges.count < ClusterPlanCommitment.maximumDependencyEdges else {
                            throw ClusterPlanCommitmentError.invalidDependencies
                        }
                        edges.insert(.init(dependent: dependent, prerequisite: prerequisite, condition: runtimeCondition))
                        prerequisites[dependent, default: []].insert(prerequisite)
                        dependents[prerequisite, default: []].insert(dependent)
                    }
                }
            }
        }
        try Self.requireAcyclic(placements.replicas, prerequisites: prerequisites, dependents: dependents)
        projectUUID = placements.projectUUID
        replicas = placements.replicas
        dependencies = edges
        byDependent = prerequisites
        byPrerequisite = dependents
    }

    private static func requireAcyclic(
        _ replicas: [ClusterReplicaPlacement],
        prerequisites: [ClusterReplicaPlacement: Set<ClusterReplicaPlacement>],
        dependents: [ClusterReplicaPlacement: Set<ClusterReplicaPlacement>]
    ) throws {
        var remaining = prerequisites.mapValues(\.count)
        var roots = replicas.filter { remaining[$0] == nil }
        var visited = 0
        while let replica = roots.popLast() {
            visited += 1
            for dependent in dependents[replica, default: []] {
                remaining[dependent, default: 0] -= 1
                if remaining[dependent] == 0 { roots.append(dependent) }
            }
        }
        guard visited == replicas.count else { throw ClusterPlanCommitmentError.invalidDependencies }
    }

    public func requireMatchingCommitment(_ commitment: ClusterPlanCommitment) throws {
        let remote = dependencies.filter { $0.dependent.nodeUUID != $0.prerequisite.nodeUUID }
        guard Set(commitment.crossNodeDependencyEdges) == remote,
              Set(replicas.map(\.nodeUUID)).isSubset(of: Set(commitment.nodePlans.map(\.nodeUUID))) else {
            throw ClusterPlanCommitmentError.confirmationMismatch
        }
    }

    package func lifecycleGates(
        for nodeUUID: UUID, projectUUID: UUID, generations: [UUID: Int64], direction: Direction,
        requireRemoteRemoval: Bool = false, restarting: Bool = false
    ) throws -> [ClusterLifecycleDependencyGate] {
        guard projectUUID == self.projectUUID else { throw ClusterPlanCommitmentError.invalidDependencies }
        if restarting {
            let stops = try lifecycleGates(for: nodeUUID, projectUUID: projectUUID, generations: generations, direction: .teardown)
            let starts = try lifecycleGates(for: nodeUUID, projectUUID: projectUUID, generations: generations, direction: .start)
            let restarts = try starts.map { gate in
                guard let verified = ClusterLifecycleDependencyGate.Condition(rawValue: "restarted-\(gate.condition.rawValue)") else {
                    throw ClusterPlanCommitmentError.invalidDependencies
                }
                return ClusterLifecycleDependencyGate(waitingPlacementID: gate.waitingPlacementID, required: gate.required, condition: verified)
            }
            return (stops + restarts).sorted { $0.orderingKey.lexicographicallyPrecedes($1.orderingKey) }
        }
        let gates = try dependencies.flatMap { edge -> [ClusterLifecycleDependencyGate] in
            guard edge.dependent.nodeUUID != edge.prerequisite.nodeUUID else { return [] }
            let waiting = direction == .start ? edge.dependent : edge.prerequisite
            let source = direction == .start ? edge.prerequisite : edge.dependent
            guard waiting.nodeUUID == nodeUUID else { return [] }
            guard let waitingID = UUID(uuidString: waiting.placementID(projectUUID: projectUUID)),
                  let sourceID = UUID(uuidString: source.placementID(projectUUID: projectUUID)),
                  let generation = generations[source.nodeUUID] else { throw ClusterPlanCommitmentError.invalidDependencies }
            let target = try ClusterDependencyTarget(
                projectUUID: projectUUID, nodeUUID: source.nodeUUID, placementID: sourceID,
                placementEpoch: source.epoch, assignmentGeneration: generation
            )
            let conditions: [ClusterLifecycleDependencyGate.Condition]
            if direction == .teardown {
                conditions = requireRemoteRemoval ? [.stopped, .removed] : [.stopped]
            } else {
                guard let expected = ClusterLifecycleDependencyGate.Condition(rawValue: edge.condition.rawValue) else {
                    throw ClusterPlanCommitmentError.invalidDependencies
                }
                conditions = [expected]
            }
            return conditions.map { ClusterLifecycleDependencyGate(waitingPlacementID: waitingID, required: target, condition: $0) }
        }
        return gates.sorted { $0.orderingKey.lexicographicallyPrecedes($1.orderingKey) }
    }

    package func downReplicaSchedule() throws -> ClusterDownReplicaSchedule {
        var remaining = byPrerequisite.mapValues(\.count)
        var ready = replicas.filter { remaining[$0] == nil }
        var waves: [[ClusterOwnershipPlacement]] = []
        var scheduled = 0
        while !ready.isEmpty {
            waves.append(try ready.map { replica in
                guard let id = UUID(uuidString: replica.placementID(projectUUID: projectUUID)) else {
                    throw ClusterPlanCommitmentError.invalidDependencies
                }
                return try ClusterOwnershipPlacement(nodeUUID: replica.nodeUUID, placementID: id, epoch: replica.epoch)
            })
            scheduled += ready.count
            var next: [ClusterReplicaPlacement] = []
            for replica in ready {
                for prerequisite in byDependent[replica, default: []] {
                    remaining[prerequisite, default: 0] -= 1
                    if remaining[prerequisite] == 0 { next.append(prerequisite) }
                }
            }
            ready = next
        }
        guard scheduled == replicas.count else { throw ClusterPlanCommitmentError.invalidDependencies }
        return try ClusterDownReplicaSchedule(projectUUID: projectUUID, waves: waves)
    }

    public func readyReplicas(
        direction: Direction, completed: Set<ClusterReplicaPlacement>, inFlight: Set<ClusterReplicaPlacement> = []
    ) throws -> [ClusterReplicaPlacement] {
        let known = Set(replicas)
        guard completed.isSubset(of: known), inFlight.isSubset(of: known), completed.isDisjoint(with: inFlight) else {
            throw ClusterPlanCommitmentError.invalidDependencies
        }
        let dependencies = direction == .start ? byDependent : byPrerequisite
        let remaining = replicas.filter { !completed.contains($0) && !inFlight.contains($0) }
        let ready = remaining.filter { dependencies[$0, default: []].isSubset(of: completed) }
        guard remaining.isEmpty || !inFlight.isEmpty || !ready.isEmpty else {
            throw ClusterPlanCommitmentError.invalidDependencies
        }
        return ready
    }
}
