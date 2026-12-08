import Foundation
import HostwrightScheduler
import HostwrightState

enum DaemonClusterSecretPlacement {
    private static let capability = "cluster-secret-policy"

    static func restrict(
        workloads: [SchedulerWorkload], nodes: [SchedulerNode], protectedWorkloads: Set<UUID>,
        allowed: (UUID) throws -> Bool
    ) throws -> (workloads: [SchedulerWorkload], nodes: [SchedulerNode]) {
        guard !protectedWorkloads.isEmpty else { return (workloads, nodes) }
        return (
            try workloads.map { workload in
                guard protectedWorkloads.contains(workload.workloadID) else { return workload }
                return try requireDelivery(workload)
            },
            try nodes.map { node in try grantDelivery(node, permitted: allowed(node.nodeID)) }
        )
    }

    private static func requireDelivery(_ workload: SchedulerWorkload) throws -> SchedulerWorkload {
        let requirements = workload.requirements
        return try SchedulerWorkload(
            requirements: .init(
                workloadID: requirements.workloadID, resources: requirements.resources, requiredArchitectures: requirements.requiredArchitectures,
                requiredRuntime: requirements.requiredRuntime, requiredProvider: requirements.requiredProvider,
                requiredCapabilities: requirements.requiredCapabilities.filter { $0 != capability } + [capability],
                controlHostNodeID: requirements.controlHostNodeID, affinity: requirements.affinity,
                tolerations: requirements.tolerations, acceleratorRequirements: requirements.acceleratorRequirements
            ),
            priority: workload.priority, subjectID: workload.subjectID, projectID: workload.projectID, topology: workload.topology,
            locality: workload.locality, disruption: workload.disruption, constraints: workload.constraints, overhead: workload.overhead,
            safetyMargin: workload.safetyMargin, binClass: workload.binClass, preemptionEligibility: workload.preemptionEligibility
        )
    }

    private static func grantDelivery(_ node: SchedulerNode, permitted: Bool) throws -> SchedulerNode {
        let snapshot = node.snapshot
        let capabilities = snapshot.capabilities.filter { $0 != capability } + (permitted ? [capability] : [])
        return try SchedulerNode(
            snapshot: .init(
                resources: snapshot.resources, architecture: snapshot.architecture, runtime: snapshot.runtime, provider: snapshot.provider,
                capabilities: capabilities, health: snapshot.health, maintenance: snapshot.maintenance, labels: snapshot.labels,
                taints: snapshot.taints, acceleratorAvailability: snapshot.acceleratorAvailability
            ),
            topologyDomains: node.topologyDomains, posture: node.posture, allocatable: node.allocatable, reservation: node.reservation,
            binClass: node.binClass, availableVolumeIDs: node.availableVolumeIDs, availablePorts: node.availablePorts,
            availableNetworkIDs: node.availableNetworkIDs
        )
    }
}
