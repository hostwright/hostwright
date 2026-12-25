import Foundation
import HostwrightRuntime
import HostwrightStorage

extension ContainerizationHelperPersistedRecord {
    mutating func bindVolumes(root: URL = LocalStorageProvider.defaultRootURL()) throws {
        guard let volumeMounts else { return }
        volumeBindings = try ContainerVolumeLease(mounts: volumeMounts, context: mutationContext, root: root).bindings
    }

    func volumeLease(root: URL = LocalStorageProvider.defaultRootURL()) throws -> ContainerVolumeLease? {
        guard let volumeMounts else { return nil }
        let lease = try ContainerVolumeLease(mounts: volumeMounts, context: mutationContext, root: root)
        guard lease.bindings == volumeBindings else {
            throw ContainerizationHelperBackendError.conflict("Managed storage changed since container creation.")
        }
        return lease
    }
}
