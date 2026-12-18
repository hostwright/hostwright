import HostwrightCore
import HostwrightRuntime
import HostwrightState

enum LifecycleProjectNetworkRemoval {
    // A completed replica saga can precede DNS and network finalization.
    static func pending(projectUUID: String, store: SQLiteStateStore) throws -> Bool {
        try store.projectDNS.load(projectUUID: projectUUID) != nil ||
            !store.networks.listNetworks(projectUUID: projectUUID).isEmpty
    }

    static func finish(
        preparation: LifecycleCommandPreparation, planSHA256: String, store: SQLiteStateStore,
        environment: CLIEnvironment, helper: (any ProjectDNSHelperDriving)?,
        runtime: (any ProjectDNSRuntimeDriving)?, authorize: @escaping @Sendable () throws -> Void
    ) async throws {
        let project = preparation.projectResourceUUID
        let inherited = RuntimeActivationAuthority.validator
        try await RuntimeActivationAuthority.$validator.withValue({
            try inherited?()
            try authorize()
        }) {
            try RuntimeActivationAuthority.validate()
            let networks = try store.networks.listNetworks(projectUUID: project)
            for network in networks {
                guard try store.networks.listAttachments(networkUUID: network.id).isEmpty else {
                    throw HostwrightDiagnostic(
                        code: .daemonConflict, message: "Project network removal requires every workload attachment to be released."
                    )
                }
            }
            if let helper, let runtime {
                try await ProjectDNSLifecycleCoordinator.remove(
                    preparation: preparation, planSHA256: planSHA256, store: store, helper: helper, runtime: runtime
                )
            }
            try RuntimeActivationAuthority.validate()
            guard try store.projectDNS.load(projectUUID: project) == nil else {
                throw HostwrightDiagnostic(code: .daemonConflict, message: "Project DNS removal is incomplete.")
            }
            try await NetworkLifecycleCoordinator.removeNetworks(
                networkUUIDs: Set(networks.map(\.id)), preparation: preparation, planSHA256: planSHA256,
                store: store, environment: environment
            )
            try RuntimeActivationAuthority.validate()
            guard try !pending(projectUUID: project, store: store) else {
                throw HostwrightDiagnostic(code: .daemonConflict, message: "Project network removal is incomplete.")
            }
        }
    }
}
