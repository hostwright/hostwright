import Foundation
import HostwrightManifest

package struct ClusterVolumePlacementGroup {
    package let services: Set<String>
    package let volumes: Set<String>

    package static func build(manifest: HostwrightManifest) -> [Self] {
        var groups: [Self] = []
        for service in manifest.services.sorted(by: { $0.name < $1.name }) {
            let volumes = Set(service.mounts.compactMap { mount in
                mount.kind == .volume ? mount.source : nil
            })
            guard !volumes.isEmpty else { continue }
            var merged = Self(services: [service.name], volumes: volumes)
            groups = groups.filter { group in
                guard !group.volumes.isDisjoint(with: volumes) else { return true }
                merged = Self(services: merged.services.union(group.services), volumes: merged.volumes.union(group.volumes))
                return false
            }
            groups.append(merged)
        }
        return groups.sorted { ($0.volumes.min() ?? "") < ($1.volumes.min() ?? "") }
    }

    static func bindings(manifest: HostwrightManifest, placements: ClusterPlacementMap) throws -> [String: UUID] {
        let placedNodes = Dictionary(grouping: placements.replicas, by: \.serviceName).mapValues { Set($0.map(\.nodeUUID)) }
        var bindings: [String: UUID] = [:]
        for group in build(manifest: manifest) {
            let nodes = group.services.compactMap { placedNodes[$0] }
            guard nodes.count == group.services.count else {
                throw ClusterPlacementError.volumeCoLocationRequired(volumes: group.volumes.sorted())
            }
            let owners = Set(nodes.joined())
            guard owners.count == 1, let owner = owners.first else {
                throw ClusterPlacementError.volumeCoLocationRequired(volumes: group.volumes.sorted())
            }
            for volume in group.volumes { bindings[volume] = owner }
        }
        return bindings
    }
}

extension ClusterPlacementMap {
    public func volumeBindings(for manifest: HostwrightManifest) throws -> [String: UUID] {
        try ClusterVolumePlacementGroup.bindings(manifest: manifest, placements: self)
    }
}
