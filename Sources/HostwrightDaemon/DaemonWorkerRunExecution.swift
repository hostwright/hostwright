import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightReconciler
import HostwrightRuntime
import HostwrightState

enum DaemonWorkerRunExecution {
    static func preview(
        _ request: ClusterWorkerRunPreviewRequest, store: SQLiteStateStore, environment: CLIEnvironment,
        authority: ClusterWorkerAssignmentAuthority, requireLink: @escaping @Sendable () throws -> Void
    ) async throws -> String {
        try requireLink()
        guard let runtime = try environment.runtimeAdapterForProvider(.appleContainerization) as? AppleContainerizationRuntimeAdapter else {
            throw ClusterAssignmentStateError.invalidAuthority
        }
        guard request.nodeUUID == authority.nodeUUID else { throw ClusterAssignmentStateError.invalidAuthority }
        let planner = ClusterWorkerRunPlanner(store: store, runtime: runtime)
        let plan: LifecyclePlan
        if let freshManifest = request.freshManifest {
            plan = try await planner.previewFresh(operation: request.operationUUID, base: request.baseOperationUUID,
                binding: request.assignment, canonicalManifest: freshManifest, service: request.service,
                timeoutSeconds: request.timeoutSeconds, authority: authority, requireLink: requireLink)
        } else {
            plan = try await planner.preview(operation: request.operationUUID, base: request.baseOperationUUID,
                assignment: request.assignment, service: request.service, timeoutSeconds: request.timeoutSeconds,
                authority: authority, requireLink: requireLink)
        }
        try requireLink()
        return try plan.canonicalJSON()
    }

    static func execute(
        _ request: ClusterWorkerRunRequest, store: SQLiteStateStore, environment: CLIEnvironment,
        authority: ClusterWorkerAssignmentAuthority, requireLink: @escaping @Sendable () throws -> Void
    ) async throws -> ClusterWorkerRunJournal.Receipt? {
        try requireLink()
        guard let runtime = try environment.runtimeAdapterForProvider(.appleContainerization) as? AppleContainerizationRuntimeAdapter else {
            throw ClusterAssignmentStateError.invalidAuthority
        }
        let plan = try JSONDecoder().decode(LifecyclePlan.self, from: Data(request.planJSON.utf8))
        guard try plan.canonicalJSON() == request.planJSON else { throw ClusterAssignmentStateError.invalidBinding }
        let executor = ClusterWorkerRunExecutor(store: store, runtime: runtime)
        let progress: ClusterWorkerRunJournal.Phase
        if let freshManifest = request.freshManifest {
            progress = try await executor.executeFresh(request.intent, plan: plan, canonicalManifest: freshManifest,
                authority: authority, requireLink: requireLink)
        } else {
            progress = try await executor.execute(request.intent, plan: plan, authority: authority, requireLink: requireLink)
        }
        try requireLink()
        if case .finished(let receipt) = progress { return receipt }
        return nil
    }
}
