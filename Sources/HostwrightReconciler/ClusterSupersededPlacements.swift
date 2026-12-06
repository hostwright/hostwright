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
        let protected = Set(manifest.services.filter { service in
            !service.volumes.isEmpty || !service.secretEnv.isEmpty || !service.clusterControlHostFeatures.isEmpty
                || service.mounts.contains { $0.kind == .volume || $0.kind == .bind }
        }.map(\.name))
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
}
