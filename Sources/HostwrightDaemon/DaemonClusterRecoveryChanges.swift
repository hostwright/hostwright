import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightState

struct DaemonClusterRecoveryChanges: Sendable {
    private let repository: ClusterRestoreReleaseRepository
    private let enrollment: ClusterEnrollmentAuthority

    init(store: SQLiteStateStore, enrollment: ClusterEnrollmentAuthority) {
        repository = ClusterRestoreReleaseRepository(store: store)
        self.enrollment = enrollment
    }

    func apply(_ change: ClusterRecoveryChange) throws -> Int64 {
        let recovery: UUID
        switch change {
        case .release(let id, _), .reauthorize(let id, _): recovery = id
        }
        try Task.checkCancellation()
        let proof = try repository.authority(recovery: recovery)
        try enrollment.verifyStoredRestoreAuthority(
            clusterUUID: proof.clusterUUID, controlNodeUUID: proof.controlNodeUUID,
            generation: proof.generation, authoritySHA256: proof.authoritySHA256
        )
        try Task.checkCancellation()
        switch change {
        case .release(_, let offline):
            return try repository.release(proof: proof, acknowledgeOffline: offline)
        case .reauthorize(_, let worker):
            let pin = try repository.retainedServerPin(node: worker, proof: proof)
            return try repository.reauthorize(node: worker, expectedServerSHA256: pin, proof: proof)
        }
    }
}
