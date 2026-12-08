import Foundation
import HostwrightCore
import HostwrightManifest
import HostwrightReconciler
import HostwrightScheduler
import HostwrightState

enum DaemonClusterDrainDestinationPlanner {
    struct Move: Encodable, Equatable, Sendable {
        let source: ClusterReplicaPlacement
        let destination: ClusterReplicaPlacement
    }

    struct Held: Encodable, Equatable, Sendable {
        let replica: ClusterReplicaPlacement
        let filterFailures: [SchedulerFilterFailure]
    }

    static func plan(
        manifest: HostwrightManifest, entry: ClusterInitialUpJournal.Entry, placement: ClusterPlacementMap,
        admitted: [ClusterReplicaPlacement], nodes: [SchedulerNode],
        otherProjects: [ClusterInitialUpJournal.PlacementUsage], reservations: [SchedulerReservationRecord],
        runReservations: [UUID: ResourceVector] = [:]
    ) throws -> (moves: [Move], held: [Held]) {
        guard !admitted.isEmpty else { return ([], []) }
        let pending = Set(admitted)
        func admissions(for manifest: HostwrightManifest, subject: String) throws -> [String: [ManifestSchedulerAdmission]] {
            Dictionary(grouping: try ManifestSchedulerAdmissionBridge.map(
                manifest: manifest, subjectID: subject, controlHostNodeID: entry.options.controlNodeUUID
            ), by: \.serviceName)
        }
        func admission(_ replica: ClusterReplicaPlacement, in byService: [String: [ManifestSchedulerAdmission]]) throws
            -> ManifestSchedulerAdmission {
            guard let service = byService[replica.serviceName], service.indices.contains(replica.replicaIndex),
                  service[replica.replicaIndex].replicaIndex == replica.replicaIndex else {
                throw ClusterAssignmentStateError.invalidBinding
            }
            return service[replica.replicaIndex]
        }

        struct WorkloadKey: Hashable {
            let project: String
            let workload: UUID
        }
        struct Occupant {
            let key: WorkloadKey
            let workload: SchedulerWorkload
        }

        let byService = try admissions(for: manifest, subject: entry.options.subject)
        let currentProject = placement.projectUUID.uuidString.lowercased()
        var occupiedByNode: [UUID: [Occupant]] = [:]
        for replica in placement.replicas where !pending.contains(replica) {
            let workload = try admission(replica, in: byService).workload
            occupiedByNode[replica.nodeUUID, default: []].append(
                Occupant(key: .init(project: currentProject, workload: workload.workloadID), workload: workload)
            )
        }
        for usage in otherProjects {
            let definition = try ManifestValidator.validated(usage.inputs.canonicalManifest)
            let map = try JSONDecoder().decode(ClusterPlacementMap.self, from: Data(usage.inputs.canonicalPlacementMapJSON.utf8))
            guard map.projectUUID == usage.projectUUID else { throw ClusterAssignmentStateError.invalidBinding }
            let planned = try admissions(for: definition, subject: usage.subject)
            for replica in map.replicas where usage.nodes.contains(replica.nodeUUID) {
                let workload = try admission(replica, in: planned).workload
                occupiedByNode[replica.nodeUUID, default: []].append(Occupant(
                    key: .init(project: usage.projectUUID.uuidString.lowercased(), workload: workload.workloadID), workload: workload
                ))
            }
        }
        var occupants: [SchedulerVictimAllocation] = []
        let reservationsByNode = Dictionary(grouping: reservations, by: \.nodeID)
        let candidates = try nodes.compactMap { node -> SchedulerNode? in
            let previous = reservationsByNode[node.nodeID, default: []]
            let reserved = try previous.map(\.resources).reduce(runReservations[node.nodeID, default: .zero]) { try $0.adding($1) }
            guard reserved == node.allocation else { throw SchedulerAdmissionError.staleInput(field: "drain-capacity-reservations") }
            // An exact project and workload reservation already contributes to the measured allocation.
            let charges = try Dictionary(grouping: previous) {
                WorkloadKey(project: $0.projectUUID, workload: $0.workloadID)
            }.mapValues { try $0.map(\.resources).reduce(ResourceVector.zero) { try $0.adding($1) } }
            var counted = Set<WorkloadKey>()
            let allocated = occupiedByNode[node.nodeID, default: []].filter { counted.insert($0.key).inserted }
            var used = reserved
            for occupant in allocated {
                let charge = try occupant.workload.capacityCharge()
                let covered = charges[occupant.key] ?? .zero
                let extra = try ResourceVector(Dictionary(uniqueKeysWithValues: charge.resourceNames.map {
                    ($0, max(0, charge[$0] - covered[$0]))
                }))
                used = try used.adding(extra)
            }
            guard used.fits(in: node.capacity) else { return nil }
            let observed = node.snapshot
            let snapshot = try NodePlacementSnapshot(
                nodeID: node.nodeID, capacity: observed.capacity, allocation: used, architecture: observed.architecture,
                runtime: observed.runtime, provider: observed.provider, capabilities: observed.capabilities, health: observed.health,
                maintenance: observed.maintenance, labels: observed.labels, taints: observed.taints,
                acceleratorAvailability: observed.acceleratorAvailability
            )
            try occupants.append(contentsOf: allocated.map { occupant in
                let workload = occupant.workload
                let identifier = HostwrightResourceUUID.legacy(
                    kind: "cluster-drain-occupant", identifier: "\(occupant.key.project):\(workload.workloadID.uuidString.lowercased())"
                )
                guard let workloadID = UUID(uuidString: identifier) else { throw ClusterAssignmentStateError.invalidBinding }
                return try SchedulerVictimAllocation(
                    workloadID: workloadID, nodeID: node.nodeID, allocation: workload.capacityCharge(),
                    subjectID: workload.subjectID, projectID: workload.projectID, priority: workload.priority,
                    disruptionCostBasisPoints: 0, preemptible: false, topologyGroupID: workload.topology.groupID
                )
            })
            return try SchedulerNode(
                snapshot: snapshot, topologyDomains: node.topologyDomains, posture: node.posture, allocatable: node.allocatable,
                reservation: node.reservation, binClass: node.binClass, availableVolumeIDs: node.availableVolumeIDs,
                availablePorts: node.availablePorts, availableNetworkIDs: node.availableNetworkIDs
            )
        }
        guard !candidates.isEmpty else { return ([], admitted.map { Held(replica: $0, filterFailures: []) }) }
        let workloads = try admitted.map { try admission($0, in: byService).workload }
        let decisions = try SchedulerEngine().plan(SchedulerEngineInput(pendingWorkloads: workloads, nodes: candidates, victimAllocations: occupants))
        let outcomes = Dictionary(uniqueKeysWithValues: decisions.workloadDecisions.map { ($0.workloadID, $0) })
        var moves: [Move] = []
        var held: [Held] = []
        for (replica, workload) in zip(admitted, workloads) {
            guard replica.epoch < Int64.max, let decision = outcomes[workload.workloadID] else {
                throw ClusterAssignmentStateError.invalidBinding
            }
            if let destination = decision.chosenNodeID {
                moves.append(.init(source: replica, destination: .init(
                    serviceName: replica.serviceName, replicaIndex: replica.replicaIndex, nodeUUID: destination, epoch: replica.epoch + 1
                )))
            } else {
                held.append(.init(replica: replica, filterFailures: decision.filterFailures))
            }
        }
        return (moves, held)
    }
}
