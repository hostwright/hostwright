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
        guard let name = manifest.project,
              let project = UUID(uuidString: HostwrightResourceUUID.legacy(kind: "project", identifier: "project-\(name)")) else {
            throw ClusterPlanCommitmentError.invalidNodeSet
        }
        let snapshot = try ClusterLifecycleSchedulerNodes(store: store).snapshot(
            input: SchedulerEngineInput(pendingWorkloads: [], nodes: []),
            identity: identity, provider: provider.rawValue, runtime: runtime, now: now, refreshControl: false
        )
        let constrained = try DaemonClusterVolumePlacement.constrain(
            manifest: manifest, projectUUID: project, projectID: "project-\(name)", store: store,
            admissions: admissions, candidates: snapshot.input.nodes
        )
        let workloads = try constrained.workloads.map { try LifecycleSchedulerWorkloads.providerWorkload($0, providerID: provider) }
        let input = try SchedulerEngineInput(pendingWorkloads: workloads, nodes: constrained.nodes, snapshotQuality: snapshot.input.snapshotQuality)
        let decision = try SchedulerEngine().plan(input)
        return PlacementExplanation(decision: decision, admissions: admissions, exclusions: snapshot.exclusions)
    }
}
