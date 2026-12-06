import Foundation
import HostwrightCLI
import HostwrightCore
import HostwrightManifest
import HostwrightReconciler
import HostwrightRuntime
import HostwrightScheduler
import HostwrightState

struct ClusterPlacementAdvisor {
    let store: SQLiteStateStore

    func explain(
        manifest: HostwrightManifest, subjectID: String, provider: RuntimeProviderID, runtime: String, now: Date
    ) throws -> PlacementExplanation {
        guard let identity = try ClusterNodeRepository(store: store).localControlIdentity() else {
            throw HostwrightDiagnostic(code: .daemonDenied, message: "Placement explanations require an initialized cluster.")
        }
        let admissions = try ManifestSchedulerAdmissionBridge.map(
            manifest: manifest, subjectID: subjectID, controlHostNodeID: identity.nodeUUID
        )
        let workloads = try admissions.map {
            try LifecycleSchedulerWorkloads.providerWorkload($0.workload, providerID: provider)
        }
        let input = try SchedulerEngineInput(pendingWorkloads: workloads, nodes: [])
        let snapshot = try ClusterLifecycleSchedulerNodes(store: store).snapshot(
            input: input, identity: identity, provider: provider.rawValue, runtime: runtime, now: now, refreshControl: false
        )
        let decision = try SchedulerEngine().plan(snapshot.input)
        return PlacementExplanation(decision: decision, admissions: admissions, exclusions: snapshot.exclusions)
    }
}
