import Foundation
import HostwrightSecrets
import HostwrightState

package enum ClusterRunSecretItem {
    package static func reference(_ binding: ClusterRunSecretBinding) throws -> HostwrightSecretReference {
        try HostwrightSecretReference(service: "io.hostwright.cluster.run", account: binding.storageUUID.uuidString.lowercased())
    }
}
