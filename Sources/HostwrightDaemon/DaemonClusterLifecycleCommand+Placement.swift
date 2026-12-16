import Foundation
import HostwrightCore
import HostwrightReconciler
import HostwrightScheduler

extension DaemonClusterLifecycleCommand {
    static func makePlacement(
        project: UUID, admissions: [ManifestSchedulerAdmission], workloads: [SchedulerWorkload], candidates: [SchedulerNode],
        missingSecretPlacementGrant: Bool = false
    ) throws -> ClusterPlacementMap {
        let candidateNodes = Set(candidates.map(\.nodeID))
        if let admission = admissions.first(where: {
            $0.workload.requirements.controlHostNodeID.map { !candidateNodes.contains($0) } ?? false
        }) {
            let requirements = admission.workload.requirements
            let reasons = SchedulerControlHostFeature.allCases
                .filter { requirements.requiredCapabilities.contains($0.rawValue) }
                .map(\.description)
            let message = (["Service '\(admission.serviceName)' requires placement on the control node."] + reasons)
                .joined(separator: " ")
            throw HostwrightDiagnostic(code: .daemonUnavailable, message: message)
        }
        guard !missingSecretPlacementGrant else {
            throw HostwrightDiagnostic(code: .secretDenied, message: "No eligible enrolled worker is authorized to receive this project's secrets.")
        }
        guard !workloads.isEmpty, !candidates.isEmpty else {
            throw HostwrightDiagnostic(code: .daemonUnavailable, message: "No enrolled worker is available for this project.")
        }
        // A one-node plan hides the other domains, so even a hard skew
        // limit can appear satisfied when every replica lands on one node.
        if workloads.allSatisfy({ $0.requirements.affinity.topologySpreads.isEmpty }) {
            for candidate in candidates {
                let plan = try SchedulerEngine().plan(SchedulerEngineInput(pendingWorkloads: workloads, nodes: [candidate]))
                if plan.workloadDecisions.allSatisfy({ $0.chosenNodeID == candidate.nodeID }) {
                    return ClusterPlacementMap(projectUUID: project, replicas: admissions.map {
                        ClusterReplicaPlacement(serviceName: $0.serviceName, replicaIndex: $0.replicaIndex, nodeUUID: candidate.nodeID, epoch: 1)
                    })
                }
            }
        }

        let plan = try SchedulerEngine().plan(SchedulerEngineInput(pendingWorkloads: workloads, nodes: candidates))
        let byWorkload = Dictionary(uniqueKeysWithValues: plan.workloadDecisions.compactMap { decision in
            decision.chosenNodeID.map { (decision.workloadID, $0) }
        })
        let replicas = try admissions.map { admission in
            guard let node = byWorkload[admission.workloadID] else {
                throw HostwrightDiagnostic(code: .daemonUnavailable, message: "Enrolled workers cannot admit every replica in this project.")
            }
            return ClusterReplicaPlacement(serviceName: admission.serviceName, replicaIndex: admission.replicaIndex, nodeUUID: node, epoch: 1)
        }
        return ClusterPlacementMap(projectUUID: project, replicas: replicas)
    }
}
