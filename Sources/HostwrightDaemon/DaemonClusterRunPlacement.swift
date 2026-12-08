import Foundation
import HostwrightCLI
import HostwrightCore
import HostwrightManifest
import HostwrightReconciler
import HostwrightRuntime
import HostwrightScheduler
import HostwrightState

struct DaemonClusterRunPlacement: Sendable {
    struct Selection: Equatable, Sendable {
        let nodeUUID: UUID
        let pin: ClusterNodeRepository.PlacementPin
        let charge: ResourceVector
        let occupancy: ClusterControlRunJournal.CapacityInputs
        let assignedCharge: ResourceVector
    }

    let store: SQLiteStateStore

    func select(
        manifest: HostwrightManifest, service: String, subject: String, project: UUID, eligibleNodes: Set<UUID>, now: Date = Date()
    ) throws -> Selection {
        let roster = ClusterNodeRepository(store: store)
        guard let identity = try roster.localControlIdentity(), let name = manifest.project else {
            throw HostwrightDiagnostic(code: .daemonDenied, message: "Cluster Run requires initialized cluster membership and a named project.")
        }
        let admissions = try ManifestSchedulerAdmissionBridge.map(manifest: manifest, subjectID: subject, controlHostNodeID: identity.nodeUUID)
        guard let admission = admissions.first(where: { $0.serviceName == service && $0.replicaIndex == 0 }) else {
            throw HostwrightDiagnostic(code: .commandUsage, message: "Cluster Run requires one service from the project manifest.")
        }
        try admission.requireRuntimeAdmission()
        let snapshot = try ClusterLifecycleSchedulerNodes(store: store).snapshot(
            input: SchedulerEngineInput(pendingWorkloads: [], nodes: []), identity: identity,
            provider: RuntimeProviderID.appleContainerization.rawValue, runtime: "unreported", now: now, refreshControl: false
        )
        let candidates = snapshot.input.nodes.filter { eligibleNodes.contains($0.nodeID) }
        guard let authority = try ClusterWorkerRemovalRepository(store: store).controlAuthority(),
              authority.controlNodeUUID == identity.nodeUUID else { throw ClusterAssignmentStateError.invalidAuthority }
        let occupancy = try ClusterControlRunJournal(store: store).capacityInputs(nodes: Set(candidates.map(\.nodeID)), authority: authority)
        var assigned: [UUID: ResourceVector] = [:]
        let eligible = try candidates.compactMap { node -> SchedulerNode? in
            guard let inputs = occupancy[node.nodeID], inputs.allocated == node.allocation else {
                throw SchedulerAdmissionError.staleInput(field: "cluster-run-allocation")
            }
            let extra = try Self.assignedCharge(inputs, node: node.nodeID, control: identity.nodeUUID)
            let allocation = try inputs.allocated.adding(extra)
            guard allocation.fits(in: node.capacity) else { return nil }
            assigned[node.nodeID] = extra
            let observed = node.snapshot
            let placement = try NodePlacementSnapshot(nodeID: node.nodeID, capacity: node.capacity, allocation: allocation,
                architecture: observed.architecture, runtime: observed.runtime, provider: observed.provider,
                capabilities: observed.capabilities, health: observed.health, maintenance: observed.maintenance,
                labels: observed.labels, taints: observed.taints, acceleratorAvailability: observed.acceleratorAvailability)
            return try SchedulerNode(snapshot: placement, topologyDomains: node.topologyDomains, posture: node.posture,
                allocatable: node.allocatable, reservation: node.reservation, binClass: node.binClass,
                availableVolumeIDs: node.availableVolumeIDs, availablePorts: node.availablePorts, availableNetworkIDs: node.availableNetworkIDs)
        }
        let constrained = try DaemonClusterVolumePlacement.constrain(manifest: manifest, projectUUID: project,
            projectID: "project-\(name)", store: store, admissions: [admission], candidates: eligible)
        let workload = try LifecycleSchedulerWorkloads.providerWorkload(constrained.workloads[0], providerID: .appleContainerization)
        let planned = try SchedulerEngine().plan(SchedulerEngineInput(pendingWorkloads: [workload], nodes: constrained.nodes,
            snapshotQuality: snapshot.input.snapshotQuality))
        guard let decision = planned.workloadDecisions.first, let node = decision.chosenNodeID,
              let report = snapshot.reports[node], let metadata = snapshot.metadataDigests[node],
              let usage = occupancy[node], let assignedCharge = assigned[node],
              let name = eligible.first(where: { $0.nodeID == node })?.snapshot.labels["hostwright.io/node"] else {
            throw HostwrightDiagnostic(code: .daemonUnavailable, message: "No eligible enrolled node has capacity for this one-off run.")
        }
        return Selection(nodeUUID: node, pin: .init(name: name, metadataDigest: metadata, report: report),
            charge: try workload.capacityCharge(), occupancy: usage, assignedCharge: assignedCharge)
    }

    private static func assignedCharge(
        _ inputs: ClusterControlRunJournal.CapacityInputs, node: UUID, control: UUID
    ) throws -> ResourceVector {
        var assigned: [ClusterControlRunJournal.CapacityInputs.Workload: ResourceVector] = [:]
        for placement in inputs.placements {
            let manifest = try ManifestValidator.validated(placement.inputs.canonicalManifest)
            let map = try JSONDecoder().decode(ClusterPlacementMap.self, from: Data(placement.inputs.canonicalPlacementMapJSON.utf8))
            guard map.projectUUID == placement.projectUUID else { throw ClusterAssignmentStateError.invalidBinding }
            let services = Dictionary(grouping: try ManifestSchedulerAdmissionBridge.map(
                manifest: manifest, subjectID: placement.subject, controlHostNodeID: control
            ), by: \.serviceName)
            for replica in map.replicas where replica.nodeUUID == node {
                guard let service = services[replica.serviceName], service.indices.contains(replica.replicaIndex),
                      service[replica.replicaIndex].replicaIndex == replica.replicaIndex else { throw ClusterAssignmentStateError.invalidBinding }
                let workload = try LifecycleSchedulerWorkloads.providerWorkload(service[replica.replicaIndex].workload, providerID: .appleContainerization)
                let key = ClusterControlRunJournal.CapacityInputs.Workload(project: placement.projectUUID, workload: workload.workloadID)
                let charge = try workload.capacityCharge()
                let previous = assigned[key, default: .zero]
                let resources = Set(charge.resourceNames).union(previous.resourceNames)
                assigned[key] = try ResourceVector(Dictionary(uniqueKeysWithValues: resources.map { ($0, max(previous[$0], charge[$0])) }))
            }
        }
        return try assigned.reduce(.zero) { total, entry in
            let (workload, charge) = entry
            let covered = inputs.reservations[workload, default: .zero]
            let extra = try ResourceVector(Dictionary(uniqueKeysWithValues: charge.resourceNames.map { ($0, max(0, charge[$0] - covered[$0])) }))
            return try total.adding(extra)
        }
    }

    func requireCurrent(
        _ selected: Selection, manifest: HostwrightManifest, service: String, subject: String,
        project: UUID, eligibleNodes: Set<UUID>, now: Date = Date()
    ) throws {
        guard eligibleNodes.contains(selected.nodeUUID) else { throw SchedulerAdmissionError.staleInput(field: "cluster-run-placement") }
        let refreshed: Selection
        do {
            refreshed = try select(manifest: manifest, service: service, subject: subject, project: project,
                eligibleNodes: [selected.nodeUUID], now: now)
        } catch let diagnostic as HostwrightDiagnostic where diagnostic.code == .daemonUnavailable {
            throw SchedulerAdmissionError.staleInput(field: "cluster-run-placement")
        }
        guard refreshed == selected else { throw SchedulerAdmissionError.staleInput(field: "cluster-run-placement") }
    }
}
