import HostwrightCore
import HostwrightManifest

package struct ClusterCleanupRequest: Sendable {
    package static let confirmationPrefix = "cleanup-cluster-"

    package let manifestPath: String
    package let manifest: HostwrightManifest
    package let stateDatabasePath: String
    package let confirmation: CleanupConfirmation
    package let hasProfile: Bool

    package init(manifestPath: String, manifest: HostwrightManifest, stateDatabasePath: String,
                 confirmation: CleanupConfirmation, hasProfile: Bool) {
        self.manifestPath = manifestPath
        self.manifest = manifest
        self.stateDatabasePath = stateDatabasePath
        self.confirmation = confirmation
        self.hasProfile = hasProfile
    }
}

extension CleanupCommandRunner {
    func clusterCleanup(_ manifest: HostwrightManifest) throws -> CLIRunResult? {
        if let cleanup = environment.runClusterCleanup, let caller = environment.clusterLifecycleCaller {
            let request = ClusterCleanupRequest(manifestPath: manifestPath, manifest: manifest,
                stateDatabasePath: stateStoreConfiguration.databasePath, confirmation: confirmation,
                hasProfile: teamProfilePath != nil || approvalRecordPath != nil)
            if let result = try hostwrightWaitForAsync({ try await cleanup(request, caller) }) { return result }
        }
        if case .confirmed(let token) = confirmation, token.hasPrefix(ClusterCleanupRequest.confirmationPrefix) {
            throw HostwrightDiagnostic(code: .confirmationMismatch,
                message: "Use the initialized control daemon for this cluster cleanup confirmation.")
        }
        return nil
    }
}
