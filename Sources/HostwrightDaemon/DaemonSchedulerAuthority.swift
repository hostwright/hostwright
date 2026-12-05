import CryptoKit
import Foundation
import HostwrightControlPlane
import HostwrightCore
import HostwrightRuntime
import HostwrightState

struct SchedulerControlAuthoritySnapshot: Sendable {
  let projectUUID: String
  let configDigest: String
  let profileDigest: String
  let lifecyclePlanDigest: String
  let workloadBindings: [SchedulerDecisionWorkloadBinding]
  let currentAuthorities: [UUID: SchedulerAdmissionCurrentAuthority]
  let controlNodeID: UUID?
  let advisoryCapacity: [UUID: SchedulerNodeCapacitySnapshot]
  var advisoryMetadataDigests: [UUID: String] = [:]

  func currentAuthority(for binding: SchedulerDecisionWorkloadBinding) throws -> SchedulerAdmissionCurrentAuthority {
    if let controlNodeID, binding.nodeID != controlNodeID {
      guard let report = advisoryCapacity[binding.nodeID],
            report.generation == binding.capacityGeneration,
            report.capacityDigest == binding.capacityDigest else {
        throw SchedulerAdmissionError.staleInput(field: "apply-authority")
      }
      if let expected = binding.nodeMetadataDigest, advisoryMetadataDigests[binding.nodeID] != expected {
        throw SchedulerAdmissionError.staleInput(field: "node-placement-metadata")
      }
      throw SchedulerControlOperationError.remotePlacementRequiresAssignment
    }
    guard let current = currentAuthorities[binding.workloadID] else {
      throw SchedulerControlOperationError.staleAuthority
    }
    return current
  }
}

extension HostwrightDaemonControlService {
  static func makeSchedulerPressureRefresher(
    store: SQLiteStateStore, pressureCoordinator: SchedulerPressureAuthorityCoordinator,
    runtimeMetadata: RuntimeAdapterMetadata,
    runtimeVersion: @escaping @Sendable () throws -> String
  ) -> SchedulerControlOperations.PressureRefresher {
    { input in
      try Self.validateGenericSchedulerProvider(runtimeMetadata.providerID)
      let version = try runtimeVersion()
      let roster = ClusterNodeRepository(store: store)
      if let identity = try roster.localControlIdentity() {
        return try ClusterLifecycleSchedulerNodes(store: store).snapshot(
          input: input, identity: identity, provider: runtimeMetadata.providerID.rawValue,
          runtime: version, now: Date()
        )
      }
      try roster.requireStandaloneScheduling()
      guard input.nodes.count <= 1 else { throw SchedulerControlOperationError.invalidBody }
      return SchedulerPlanningSnapshot(input: try pressureCoordinator.refresh(input: input))
    }
  }

  static func makeSchedulerAuthorityProvider(
    store: SQLiteStateStore,
    repository: SchedulerAdmissionRepository,
    configPath: String,
    pressureCoordinator: SchedulerPressureAuthorityCoordinator,
    runtimeMetadata: RuntimeAdapterMetadata,
    runtimeVersion: @escaping @Sendable () throws -> String
  ) -> SchedulerControlOperations.AuthorityProvider {
    { projectIdentifier, decision, planning in
      try Self.validateGenericSchedulerProvider(runtimeMetadata.providerID)
      let currentRuntimeVersion = try runtimeVersion()
      let project: SchedulerProjectAuthoritySnapshot
      if HostwrightResourceUUID.isValid(projectIdentifier) {
        guard let resolved = try repository.projectAuthority(
          forResourceUUID: projectIdentifier
        ) else {
          throw SchedulerControlOperationError.authorityUnavailable
        }
        project = resolved
      } else {
        guard let resolved = try repository.projectAuthority(
          forProjectID: projectIdentifier
        ) else {
          throw SchedulerControlOperationError.authorityUnavailable
        }
        project = resolved
      }
      let configData = try Data(contentsOf: URL(fileURLWithPath: configPath))
      let configDigest = SHA256.hash(data: configData)
        .map { String(format: "%02x", $0) }.joined()
      let profileDigest = SHA256.hash(
        data: try ControlPlaneCanonicalJSON.encode(store.workloadProfiles.listProfiles())
      ).map { String(format: "%02x", $0) }.joined()
      let lifecyclePlanDigest = project.manifestDigest
      let formatter = ISO8601DateFormatter()
      let now = Date()
      let createdAt = formatter.string(from: now)
      let expiresAt = formatter.string(from: now.addingTimeInterval(300))

      let roster = ClusterNodeRepository(store: store)
      let controlNodeID = try roster.localControlIdentity()?.nodeUUID
      if controlNodeID == nil { try roster.requireStandaloneScheduling() }
      var advisoryCapacity: [UUID: SchedulerNodeCapacitySnapshot] = [:]
      var advisoryMetadataDigests: [UUID: String] = [:]
      let bindings: [SchedulerDecisionWorkloadBinding]
      if let planning {
        guard planning.controlNodeID == controlNodeID else {
          throw SchedulerAdmissionError.staleInput(field: "cluster-control-identity")
        }
        let input = planning.input
        let workloads = Dictionary(uniqueKeysWithValues: input.pendingWorkloads.map {
          ($0.workloadID, $0)
        })
        bindings = try decision.workloadDecisions
          .filter { $0.outcome != .unschedulable }
          .map { workloadDecision in
            guard let workload = workloads[workloadDecision.workloadID],
                  let nodeID = workloadDecision.chosenNodeID
                    ?? workloadDecision.preemption?.nodeID else {
              throw SchedulerControlOperationError.authorityUnavailable
            }
            if let controlNodeID, nodeID != controlNodeID {
              guard let report = planning.reports[nodeID] else {
                throw SchedulerAdmissionError.staleInput(field: "cluster-worker-capacity")
              }
              return try SchedulerDecisionWorkloadBinding(
                workloadID: workload.workloadID, nodeID: nodeID,
                resources: workloadDecision.capacityExplanation?.chargedCapacity ?? workload.requirements.request,
                capacityDigest: report.capacity.capacityDigest, capacityGeneration: report.capacity.generation,
                ownerSubjectID: workload.subjectID, projectUUID: project.resourceUUID,
                nodeMetadataDigest: planning.metadataDigests[nodeID]
              )
            }
            guard let capacity = try (planning.reports[nodeID]?.capacity ?? repository.nodeCapacity(nodeID: nodeID)) else {
              throw SchedulerControlOperationError.authorityUnavailable
            }
            guard let pressure = try (planning.reports[nodeID]?.pressure ?? repository.hostPressure(nodeID: nodeID)) else {
              throw SchedulerControlOperationError.pressureUnavailable
            }
            guard ![.critical, .unknown, .unavailable]
              .contains(pressure.posture.pressure) else {
              throw SchedulerControlOperationError.pressureUnavailable
            }
            guard let ownership = try store.ownership.loadAll().first(where: {
              $0.resourceType == "container" &&
                $0.resourceUUID == workload.workloadID.uuidString.lowercased() &&
                $0.projectResourceUUID == project.resourceUUID.lowercased() &&
                $0.projectID == project.projectID &&
                $0.projectGeneration == project.manifestVersion &&
                RuntimeProviderBinding.stableID(for: $0.runtimeAdapter) ==
                  runtimeMetadata.providerID &&
                $0.serviceName != nil &&
                RuntimeManagedResourceIdentity.isSupportedIdentifier($0.resourceIdentifier) &&
                HostwrightResourceUUID.isValid($0.resourceUUID) &&
                HostwrightResourceUUID.isValid($0.fencingToken)
            }),
              let serviceName = ownership.serviceName,
              let ownershipProjectUUID = ownership.projectResourceUUID else {
              throw SchedulerControlOperationError.authorityUnavailable
            }
            let runtimeOwnership = try SchedulerRuntimeOwnershipBinding(
              resourceIdentifier: ownership.resourceIdentifier,
              resourceType: ownership.resourceType,
              resourceUUID: ownership.resourceUUID,
              resourceGeneration: Int64(ownership.resourceGeneration),
              projectUUID: ownershipProjectUUID,
              projectName: project.projectName,
              projectGeneration: Int64(ownership.projectGeneration),
              serviceName: serviceName,
              instanceName: nil,
              identityVersion: ownership.identityVersion,
              providerID: runtimeMetadata.providerID,
              providerAPIVersion: runtimeMetadata.providerAPIVersion,
              providerVersion: currentRuntimeVersion,
              providerGeneration: Int64(ownership.providerGeneration),
              fencingToken: ownership.fencingToken
            )
            return try SchedulerDecisionWorkloadBinding(
              workloadID: workload.workloadID,
              nodeID: nodeID,
              resources: workloadDecision.capacityExplanation?.chargedCapacity
                ?? workload.requirements.request,
              capacityDigest: capacity.capacityDigest,
              capacityGeneration: capacity.generation,
              ownerSubjectID: workload.subjectID,
              projectUUID: project.resourceUUID,
              runtimeOwnership: runtimeOwnership,
              nodeMetadataDigest: planning.metadataDigests[nodeID]
            )
          }
      } else {
        guard let artifact = try repository.decisionArtifact(id: decision.decisionID) else {
          throw SchedulerControlOperationError.authorityUnavailable
        }
        bindings = artifact.workloadBindings
        for binding in bindings {
          if let controlNodeID, binding.nodeID != controlNodeID {
            if let entry = try roster.load(nameOrUUID: binding.nodeID.uuidString, now: now),
               ClusterLifecycleSchedulerNodes.exclusionReason(entry) == nil {
              advisoryCapacity[binding.nodeID] = entry.capacity?.capacity
              advisoryMetadataDigests[binding.nodeID] = try entry.placementMetadataDigest()
            }
            continue
          }
          try Self.validateGenericSchedulerRuntimeOwnership(
            binding.runtimeOwnership, actualProviderID: runtimeMetadata.providerID
          )
        }
      }

      let localBindings = bindings.filter { controlNodeID == nil || $0.nodeID == controlNodeID }
      if planning == nil, !localBindings.isEmpty {
        if let controlNodeID {
          _ = try ClusterControlCapacitySampler(store: store).measure(nodeID: controlNodeID, now: now)
        } else {
          _ = try pressureCoordinator.refresh(nodeIDs: localBindings.map(\.nodeID))
        }
      }

      let authorities = try Dictionary(uniqueKeysWithValues: localBindings.map { binding in
        guard let pressure = try repository.hostPressure(nodeID: binding.nodeID) else {
          throw SchedulerControlOperationError.pressureUnavailable
        }
        guard ![.critical, .unknown, .unavailable]
          .contains(pressure.posture.pressure) else {
          throw SchedulerControlOperationError.pressureUnavailable
        }
        guard let capacity = try repository.nodeCapacity(nodeID: binding.nodeID) else {
          throw SchedulerControlOperationError.authorityUnavailable
        }
        let fence = try repository.fencingState(nodeID: binding.nodeID)
        let authority = try SchedulerAdmissionCurrentAuthority(
          nodeCapacityDigest: capacity.capacityDigest,
          nodeCapacityGeneration: capacity.generation,
          configDigest: configDigest,
          profileDigest: profileDigest,
          lifecyclePlanDigest: lifecyclePlanDigest,
          expectedNodeEpoch: fence.nodeEpoch,
          expectedPressureGeneration: pressure.generation,
          expectedPressureEvidenceDigest: pressure.evidenceDigest,
          expectedPressurePosture: pressure.posture.pressure,
          leaseCreatedAt: createdAt,
          leaseExpiresAt: expiresAt
        )
        return (binding.workloadID, authority)
      })
      return SchedulerControlAuthoritySnapshot(
        projectUUID: project.resourceUUID.lowercased(),
        configDigest: configDigest,
        profileDigest: profileDigest,
        lifecyclePlanDigest: lifecyclePlanDigest,
        workloadBindings: bindings,
        currentAuthorities: authorities, controlNodeID: controlNodeID, advisoryCapacity: advisoryCapacity,
        advisoryMetadataDigests: advisoryMetadataDigests
      )
    }
  }
}
