import Foundation
import HostwrightManifest
import HostwrightState

extension ClusterPlacementMap {
    package func supersededLocalReplicas(
        replacedBy replacement: ClusterPlacementMap, manifest: HostwrightManifest, source: UUID, control: UUID
    ) throws -> [ClusterReplicaPlacement] {
        guard replacement.projectUUID == projectUUID else { throw ClusterAssignmentStateError.invalidBinding }
        let graph = try ClusterReplicaActionGraph(manifest: manifest, placements: self, controlNodeUUID: control)
        try replacement.validate(manifest: manifest, nodeUUID: source, controlNodeUUID: control)

        let retained = Set(replacement.replicas)
        let departing = replicas.filter { $0.nodeUUID == source && !retained.contains($0) }
        let otherPlacements = replicas.filter { $0.nodeUUID != source }
        let protected = Self.retainedServiceNames(in: manifest)
        let successors = Dictionary(grouping: replacement.replicas, by: \.serviceName)
        guard !departing.isEmpty, otherPlacements.allSatisfy(retained.contains),
              departing.allSatisfy({ former in
                  guard !protected.contains(former.serviceName),
                        let replicas = successors[former.serviceName], replicas.indices.contains(former.replicaIndex) else {
                      return false
                  }
                  let successor = replicas[former.replicaIndex]
                  return successor.nodeUUID != source && successor.epoch > former.epoch
              }) else { throw ClusterAssignmentStateError.invalidBinding }

        let moving = Set(departing)
        guard !graph.dependencies.contains(where: { edge in
            edge.dependent.nodeUUID == source && retained.contains(edge.dependent) && moving.contains(edge.prerequisite)
        }) else { throw ClusterAssignmentStateError.invalidBinding }
        return departing
    }

    package func isolatedReplacementCandidates(
        manifest: HostwrightManifest, source: UUID, control: UUID, proposed: Set<ClusterReplicaPlacement>? = nil
    ) throws -> [ClusterReplicaPlacement] {
        let graph = try ClusterReplicaActionGraph(manifest: manifest, placements: self, controlNodeUUID: control)
        let local = replicas.filter { $0.nodeUUID == source }
        let protected = Self.retainedServiceNames(in: manifest)
        var held = Set(local.filter { protected.contains($0.serviceName) || proposed?.contains($0) == false })
        // Keep every source-local dependency component containing a retained replica together.
        let localEdges = graph.dependencies.filter { $0.dependent.nodeUUID == source && $0.prerequisite.nodeUUID == source }
        var neighbors: [ClusterReplicaPlacement: Set<ClusterReplicaPlacement>] = [:]
        for edge in localEdges {
            neighbors[edge.dependent, default: []].insert(edge.prerequisite)
            neighbors[edge.prerequisite, default: []].insert(edge.dependent)
        }
        var pending = Array(held)
        while let replica = pending.popLast() {
            for adjacent in neighbors[replica, default: []] where held.insert(adjacent).inserted {
                pending.append(adjacent)
            }
        }
        return local.filter { !held.contains($0) }
    }

    private static func retainedServiceNames(in manifest: HostwrightManifest) -> Set<String> {
        Set(manifest.services.filter { !$0.permitsIsolatedReplacement }.map(\.name))
    }
}
