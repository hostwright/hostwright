import Foundation
import HostwrightCore
import HostwrightManifest
import HostwrightReconciler
import HostwrightState

extension StorageLifecycleCoordinator {
    static let topologyNodeID = ClusterVolumeTopologyRepository.legacyNodeID

    static func localTopologyNodeID(store: SQLiteStateStore) throws -> String {
        try ClusterVolumeTopologyRepository(store: store).localNode()?.id.uuidString.lowercased() ?? topologyNodeID
    }

    static func namedVolumeTopology(
        manifest: HostwrightManifest, projectUUID: UUID, projectID: String, plan: LifecyclePlan,
        cluster: ClusterLifecycleExecutionContext?, store: SQLiteStateStore
    ) throws -> (nodeID: String, allowsLegacy: Bool, declarations: [String: HostwrightVolumeDeclaration]) {
        let topology = ClusterVolumeTopologyRepository(store: store)
        let local = try topology.localNode()
        let nodeID = local?.id.uuidString.lowercased() ?? topologyNodeID
        if let cluster {
            let assignment = cluster.assignment
            try ClusterWorkerAssignmentJournal(store: store).requireCurrent(assignment, authority: cluster.sessionAuthority)
            guard let local, !local.isControl, local.id == assignment.nodeUUID,
                  projectUUID == assignment.binding.projectUUID, plan.planSHA256 == assignment.binding.nodePlanSHA256,
                  plan.manifestSHA256 == assignment.binding.manifestSHA256, plan.clusterScope?.nodeUUID == local.id else {
                throw HostwrightDiagnostic(code: .storageConflict, message: "The verified cluster assignment does not match the local storage node.")
            }
            let placement = try JSONDecoder().decode(ClusterPlacementMap.self, from: Data(assignment.inputs.canonicalPlacementMapJSON.utf8))
            guard placement.projectUUID == projectUUID else {
                throw HostwrightDiagnostic(code: .storageConflict, message: "Volume placement belongs to a different project.")
            }
            let owners = try placement.volumeBindings(for: manifest)
            return (nodeID, false, manifest.volumes.filter { owners[$0.key] == local.id })
        }
        guard local?.isControl != false else {
            throw HostwrightDiagnostic(code: .storageConflict, message: "Named volumes on a worker require a verified cluster assignment.")
        }
        if let local {
            let owners = try topology.owners(projectUUID: projectUUID, localProjectID: projectID, volumes: Set(manifest.volumes.keys))
            if let remote = owners.keys.sorted().first(where: { owners[$0] != local.id }) {
                throw HostwrightDiagnostic(code: .storageConflict, message: "Named volume '\(remote)' belongs to a worker. Use its cluster assignment.")
            }
        }
        return (nodeID, local?.isControl == true, manifest.volumes)
    }

    static func namedVolumeSources(
        manifest: HostwrightManifest,
        projectResourceUUID: String,
        providerRootURL: URL
    ) -> [String: String] {
        Dictionary(
            uniqueKeysWithValues: manifest.volumes.keys.sorted().map {
                name in
                let volumeID = volumeID(
                    projectResourceUUID: projectResourceUUID,
                    name: name
                )
                let path = providerRootURL
                    .appendingPathComponent("volumes", isDirectory: true)
                    .appendingPathComponent(volumeID, isDirectory: true)
                    .appendingPathComponent("data", isDirectory: true)
                    .standardizedFileURL.path
                return (name, path)
            }
        )
    }

    static func volumeID(
        projectResourceUUID: String,
        name: String
    ) -> String {
        HostwrightResourceUUID.legacy(
            kind: "storage-volume",
            identifier: "\(projectResourceUUID):\(name)"
        )
    }
}
