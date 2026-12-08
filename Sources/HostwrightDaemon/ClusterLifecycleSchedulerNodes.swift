import CryptoKit
import Foundation
import HostwrightControlPlane
import HostwrightScheduler
import HostwrightState

struct ClusterLifecycleSchedulerNodes: Sendable {
    let store: SQLiteStateStore

    func snapshot(
        input: SchedulerEngineInput, identity: ClusterNodeRepository.ControlIdentity,
        provider: String, runtime: String, now: Date, refreshControl: Bool = true,
        pressure: SchedulerPressureAuthorityCoordinator? = nil
    ) throws -> SchedulerPlanningSnapshot {
        guard input.pendingWorkloads.allSatisfy({ workload in
            workload.requirements.controlHostNodeID.map { $0 == identity.nodeUUID } ?? true
        }) else {
            throw SchedulerAdmissionError.staleInput(field: "cluster-control-identity")
        }
        let roster = ClusterNodeRepository(store: store)
        if refreshControl {
            let control = try ClusterControlCapacitySampler(store: store).measure(
                nodeID: identity.nodeUUID, now: now, pressure: pressure
            )
            try roster.recordLocalControlReport(control, identity: identity, now: now)
        }

        var reports: [UUID: ClusterNodeCapacityReport] = [:]
        var metadataDigests: [UUID: String] = [:]
        var exclusions: [UUID: String] = [:]
        var runReservations: [UUID: ResourceVector] = [:]
        var nodes: [SchedulerNode] = []
        let runJournal = ClusterControlRunJournal(store: store)
        var cursor: String?
        repeat {
            let page = try roster.list(after: cursor, now: now, includeMetadata: true)
            cursor = page.nextName
            for entry in page.nodes {
                if let reason = Self.exclusionReason(entry) {
                    exclusions[entry.nodeUUID] = reason
                    continue
                }
                guard let report = entry.capacity else {
                    throw SchedulerAdmissionError.staleInput(field: "cluster-capacity")
                }
                guard let metadataDigest = try entry.placementMetadataDigest() else {
                    throw SchedulerAdmissionError.staleInput(field: "node-placement-metadata")
                }
                let (allocation, runs) = try runJournal.allocation(node: entry.nodeUUID)
                guard allocation.fits(in: report.capacity.capacity) else {
                    exclusions[entry.nodeUUID] = "allocation-exceeds-capacity"
                    continue
                }
                let isControl = entry.nodeUUID == identity.nodeUUID
                let placement = try NodePlacementSnapshot(
                    nodeID: entry.nodeUUID, capacity: report.capacity.capacity, allocation: allocation,
                    architecture: "arm64", runtime: isControl ? runtime : "unreported",
                    provider: isControl ? provider : "unreported",
                    labels: entry.schedulerLabels, taints: entry.taints ?? []
                )
                nodes.append(try SchedulerNode(snapshot: placement, topologyDomains: placement.labels, posture: report.pressure.posture))
                reports[entry.nodeUUID] = report
                metadataDigests[entry.nodeUUID] = metadataDigest
                if !runs.isEmpty { runReservations[entry.nodeUUID] = runs }
            }
        } while cursor != nil
        guard try roster.localControlIdentity() == identity else {
            throw SchedulerAdmissionError.staleInput(field: "cluster-control-identity")
        }
        return SchedulerPlanningSnapshot(
            input: try input.replacingNodes(nodes, snapshotQuality: SchedulerSnapshotQuality(
                sourceGeneration: Self.sourceGeneration(reports: reports, exclusions: exclusions)
            )),
            controlNodeID: identity.nodeUUID,
            reports: reports,
            exclusions: exclusions,
            metadataDigests: metadataDigests,
            runReservations: runReservations
        )
    }

    static func exclusionReason(_ entry: ClusterNodeStatusRecord) -> String? {
        if entry.condition == "Revoked" { return "revoked" }
        if entry.condition == "VersionSkew" { return "version-skew" }
        if entry.capacityStatus == .stale { return "capacity-stale" }
        if entry.capacityStatus == .unavailable { return "capacity-unavailable" }
        if entry.condition != "Ready" { return "node-not-ready" }
        if entry.cordoned { return "cordoned" }
        return nil
    }

    private static func sourceGeneration(
        reports: [UUID: ClusterNodeCapacityReport], exclusions: [UUID: String]
    ) -> String {
        let evidence = reports.map { nodeID, report in
            [nodeID.uuidString, String(report.capacity.generation), report.capacity.capacityDigest,
             String(report.pressure.generation), report.pressure.evidenceDigest].joined(separator: ":")
        } + exclusions.map { "\($0.key.uuidString):\($0.value)" }
        let digest = SHA256.hash(data: Data(evidence.sorted().joined(separator: "\n").utf8))
        return "cluster-" + digest.map { String(format: "%02x", $0) }.joined()
    }
}

extension ClusterNodeStatusRecord {
    var schedulerLabels: [String: String] {
        var placementLabels = labels ?? [:]
        placementLabels["hostwright.io/node"] = name
        placementLabels["hostwright.io/architecture"] = "arm64"
        return placementLabels
    }
}

struct SchedulerPlanningSnapshot: Sendable {
    let input: SchedulerEngineInput
    var controlNodeID: UUID? = nil
    var reports: [UUID: ClusterNodeCapacityReport] = [:]
    var exclusions: [UUID: String] = [:]
    var metadataDigests: [UUID: String] = [:]
    var runReservations: [UUID: ResourceVector] = [:]

    func encodeDecision(_ decision: SchedulerDecision) throws -> Data {
        let data = try ControlPlaneCanonicalJSON.encode(decision)
        guard !exclusions.isEmpty else { return data }
        let result = try JSONDecoder().decode(ControlPlaneJSONValue.self, from: data)
        guard case .object(var fields) = result else { return data }
        fields["excludedNodes"] = .object(Dictionary(uniqueKeysWithValues: exclusions.map {
            ($0.key.uuidString.lowercased(), .string($0.value))
        }))
        return try ControlPlaneCanonicalJSON.encode(ControlPlaneJSONValue.object(fields))
    }
}

extension SchedulerEngineInput {
    func replacingNodes(
        _ nodes: [SchedulerNode], snapshotQuality: SchedulerSnapshotQuality
    ) throws -> Self {
        // Caller-supplied placements cannot discount the roster's recorded allocations.
        try Self(
            pendingWorkloads: pendingWorkloads, nodes: nodes, fairnessStates: fairnessStates,
            victimAllocations: victimAllocations,
            disruptionBudgets: disruptionBudgets, antiChurnThresholdBasisPoints: antiChurnThresholdBasisPoints,
            scoringWeights: scoringWeights, overcommitRatios: overcommitRatios,
            preemptionPolicy: preemptionPolicy, queuePolicy: queuePolicy, stabilityPolicy: stabilityPolicy,
            snapshotQuality: snapshotQuality, limits: limits
        )
    }
}
