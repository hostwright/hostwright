import Foundation
import HostwrightCore
import HostwrightManifest
import HostwrightReconciler
import HostwrightScheduler
import HostwrightState

enum DaemonClusterVolumePlacement {
    static func constrain(
        manifest: HostwrightManifest, projectUUID: UUID, projectID: String, store: SQLiteStateStore,
        admissions: [ManifestSchedulerAdmission], candidates: [SchedulerNode]
    ) throws -> (workloads: [SchedulerWorkload], nodes: [SchedulerNode]) {
        let groups = ClusterVolumePlacementGroup.build(manifest: manifest)
        let owners = try ClusterVolumeTopologyRepository(store: store).owners(
            projectUUID: projectUUID, localProjectID: projectID, volumes: Set(groups.flatMap(\.volumes))
        )
        guard !owners.isEmpty else { return (admissions.map(\.workload), candidates) }
        var volumesByService: [String: Set<String>] = [:]
        for group in groups {
            let bound = group.volumes.filter { owners[$0] != nil }
            guard !bound.isEmpty else { continue }
            guard Set(bound.compactMap { owners[$0] }).count == 1 else {
                let names = bound.sorted().map { "'\($0)'" }.joined(separator: ", ")
                throw HostwrightDiagnostic(code: .unsafeExposure,
                    message: "Named volumes \(names) are bound to different nodes. Their workloads must run on one node.")
            }
            for service in group.services { volumesByService[service] = bound }
        }
        let workloads = try admissions.map { admission in
            let original = admission.workload
            guard let volumes = volumesByService[admission.serviceName] else { return original }
            let constraints = try SchedulerAdditionalPlacementConstraints(
                requiredVolumes: Array(volumes.union(original.constraints.requiredVolumes)),
                requiredPorts: original.constraints.requiredPorts, requiredNetworks: original.constraints.requiredNetworks
            )
            return try SchedulerWorkload(
                requirements: original.requirements, priority: original.priority, subjectID: original.subjectID,
                projectID: original.projectID, topology: original.topology, locality: original.locality, disruption: original.disruption,
                constraints: constraints, overhead: original.overhead, safetyMargin: original.safetyMargin,
                binClass: original.binClass, preemptionEligibility: original.preemptionEligibility
            )
        }
        let boundByNode = Dictionary(grouping: owners, by: \.value).mapValues { $0.map(\.key) }
        let nodes = try candidates.map { node in
            let available = Set(node.availableVolumeIDs).subtracting(owners.keys).union(boundByNode[node.nodeID] ?? [])
            return try SchedulerNode(
                snapshot: node.snapshot, topologyDomains: node.topologyDomains, posture: node.posture, allocatable: node.allocatable,
                reservation: node.reservation, binClass: node.binClass, availableVolumeIDs: Array(available),
                availablePorts: node.availablePorts, availableNetworkIDs: node.availableNetworkIDs
            )
        }
        return (workloads, nodes)
    }
}
