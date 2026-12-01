import Foundation
import HostwrightCore
import HostwrightManifest
import HostwrightState

extension StorageLifecycleCoordinator {
    static let topologyNodeID = ClusterVolumeTopologyRepository.legacyNodeID

    static func localTopologyNodeID(store: SQLiteStateStore) throws -> String {
        try ClusterVolumeTopologyRepository(store: store).localNode()?.id.uuidString.lowercased() ?? topologyNodeID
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
