import Foundation
import HostwrightSecrets

package enum ClusterWorkerSecretItem {
    package static func reference(_ itemID: UUID) throws -> HostwrightSecretReference {
        try HostwrightSecretReference(service: "dev.hostwright.cluster.secret.v1", account: itemID.uuidString.lowercased())
    }
}
