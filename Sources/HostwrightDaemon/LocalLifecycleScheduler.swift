import CryptoKit
import Foundation
import HostwrightCLI
import HostwrightControlPlane
import HostwrightCore
import HostwrightRuntime
import HostwrightScheduler
import HostwrightState

enum LocalLifecycleScheduler {
    static func rejection(
        request: ControlRequestEnvelope, repository: SchedulerAdmissionRepository
    ) throws -> ControlResponseEnvelope? {
        guard request.protocolRevision == .current else { return nil }
        let supported: Bool
        switch request.operation {
        case SchedulerControlOperation.plan.rawValue:
            let body = try SchedulerControlWireContract.scopedInputData(from: request.body)
            let input = try Phase09StrictDecoder.decode(
                SchedulerEngineInput.self, from: body.inputData,
                allowedKeys: SchedulerControlWireContract.inputKeys, requiredKeys: ["pendingWorkloads", "nodes"]
            )
            supported = supports(input)
        case SchedulerControlOperation.apply.rawValue:
            let body = try SchedulerControlWireContract.workloadMutationData(from: request.body)
            let projectUUID = HostwrightResourceUUID.isValid(body.projectID) ? body.projectID
                : try repository.projectResourceUUID(forProjectID: body.projectID)
            guard let projectUUID,
                  let artifact = try repository.decisionArtifact(id: body.decisionID, projectUUID: projectUUID) else { return nil }
            supported = artifact.decision.workloadDecisions.allSatisfy {
                $0.outcome != .preemptionProposed
            }
        default:
            return nil
        }
        guard !supported else { return nil }
        return ControlResponseEnvelope(
            protocolRevision: .current, requestID: request.requestID,
            status: .rejected, reasonCode: .invalidRequest,
            error: SanitizedError(
                code: "schedulerUnsupportedReleaseScope",
                message: "v0.0.2 supports local CPU/memory placement with hard constraints. This request includes deferred scheduling capabilities."
            )
        )
    }

    static func supports(_ input: SchedulerEngineInput) -> Bool {
        input.nodes.allSatisfy { RuntimeProviderID.knownValues.contains(RuntimeProviderID(rawValue: $0.snapshot.provider)) } &&
            input.fairnessStates.isEmpty && input.victimAllocations.isEmpty && input.disruptionBudgets.isEmpty &&
            input.overcommitRatios.isEmpty && !input.preemptionPolicy.preemptionAuthorized &&
            input.pendingWorkloads.allSatisfy { workload in
                Set(workload.request.resourceNames).isSubset(of: ["cpu", "memory"]) &&
                    workload.requirements.acceleratorRequirements == .zero &&
                    workload.preemptionEligibility == .nonPreempting &&
                    supportsSpreadPreference(workload) &&
                    workload.topology.preferredDomainValues.isEmpty &&
                    workload.topology.affinityWorkloadIDs.isEmpty && workload.topology.antiAffinityWorkloadIDs.isEmpty &&
                    workload.locality == .none && workload.disruption == .default
            }
    }

    private static func supportsSpreadPreference(_ workload: SchedulerWorkload) -> Bool {
        guard let key = workload.topology.spreadKey else { return true }
        return workload.requirements.affinity.topologySpreads.contains {
            $0.whenUnsatisfiable == .scheduleAnyway && $0.topologyKey == key && $0.groupID == workload.topology.groupID
        }
    }

    static func configure(
        _ environment: inout CLIEnvironment, subjectID: String, store: SQLiteStateStore, configPath: String,
        pressure: SchedulerPressureAuthorityCoordinator, runtimeMetadata: RuntimeAdapterMetadata,
        runtimeVersion: @escaping @Sendable () throws -> String
    ) {
        environment.lifecycleScheduler = context(subjectID: subjectID, store: store, configPath: configPath, pressure: pressure)
        environment.explainClusterPlacement = { manifest, subjectID in
            try ClusterPlacementAdvisor(store: store).explain(
                manifest: manifest, subjectID: subjectID,
                provider: runtimeMetadata.providerID, runtime: runtimeVersion(), now: Date()
            )
        }
    }

    static func configDigest(path: String, isControl: Bool) throws -> String {
        // A control daemon can receive all manifests through the API. Bind that
        // mode separately from any UTF-8 YAML, including a zero-byte file.
        let bytes = isControl && path.isEmpty
            ? Data([0xff]) + Data("hostwright.control.no-config.v1".utf8)
            : try Data(contentsOf: URL(fileURLWithPath: path))
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    static func context(
        subjectID: String,
        store: SQLiteStateStore,
        configPath: String,
        pressure: SchedulerPressureAuthorityCoordinator
    ) -> LifecycleSchedulerContext {
        LifecycleSchedulerContext(subjectID: subjectID) {
            let roster = ClusterNodeRepository(store: store)
            let now = Date()
            let report: ClusterNodeCapacityReport
            let labels: [String: String]
            let taints: [NodeTaint]
            let nodeMetadataDigest: String?
            let control = try roster.localControlIdentity()
            if let control {
                report = try ClusterControlCapacitySampler(store: store).measure(nodeID: control.nodeUUID, now: now)
                try roster.recordLocalControlReport(report, identity: control, now: now)
                guard let node = try roster.load(nameOrUUID: control.nodeUUID.uuidString, now: now) else {
                    throw SchedulerAdmissionError.staleInput(field: "cluster-control-identity")
                }
                labels = node.schedulerLabels
                taints = node.taints ?? []
                nodeMetadataDigest = try node.placementMetadataDigest()
            } else {
                try roster.requireStandaloneScheduling()
                report = try ClusterControlCapacitySampler(store: store).measure(
                    nodeID: ClusterControlCapacitySampler.standaloneNodeID, now: now, pressure: pressure
                )
                labels = ["hostwright.io/node": "local", "hostwright.io/architecture": "arm64"]
                taints = []
                nodeMetadataDigest = nil
            }
            let profiles = try ControlPlaneCanonicalJSON.encode(store.workloadProfiles.listProfiles())
            return LifecycleSchedulerHostSnapshot(
                capacity: report.capacity, pressure: report.pressure,
                configDigest: try configDigest(path: configPath, isControl: control != nil),
                profileDigest: SHA256.hash(data: profiles).map { String(format: "%02x", $0) }.joined(),
                labels: labels, taints: taints, nodeMetadataDigest: nodeMetadataDigest,
                observedAt: Date()
            )
        }
    }
}
