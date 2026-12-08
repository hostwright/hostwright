import Foundation
import HostwrightManifest
import HostwrightRuntime
import HostwrightState

package struct ClusterWorkerPlacementPlan: Sendable {
    package let binding: ClusterAssignmentBinding
    package let operationUUID: UUID
    package let slice: ClusterPlacementSlice
    package let localPlan: MultiServiceReconciliationPlan
    package let remoteGates: [ClusterLifecycleDependencyGate]
}

package struct ClusterAssignedPlacement: Sendable {
    package let slice: ClusterPlacementSlice
    package let scope: ClusterLifecyclePlanScope

    package func reconcile(
        observed: ObservedRuntimeState, mode: MultiServiceReconciliationMode, parallelism: Int,
        desired: DesiredRuntimeState
    ) throws -> MultiServiceReconciliationPlan {
        let projected = slice.projecting(desired)
        return try MultiServiceReconciliationPlanner(parallelism: parallelism).plan(
            placement: projected, observed: observed, mode: mode, remoteDependencyExecution: true
        )
    }
}

package struct ClusterWorkerPlacementPlanner: Sendable {
    private let assignments: ClusterWorkerAssignmentJournal

    package init(store: SQLiteStateStore) {
        assignments = ClusterWorkerAssignmentJournal(store: store)
    }

    package func plan(
        binding expected: ClusterAssignmentBinding,
        operationUUID: UUID,
        assignmentGenerations: [UUID: Int64],
        observed: ObservedRuntimeState,
        mode: MultiServiceReconciliationMode = .up,
        parallelism: Int = 1,
        ownedResourceHints: [RuntimeOwnedResourceHint] = []
    ) throws -> ClusterWorkerPlacementPlan {
        try withPlacement(
            binding: expected, operationUUID: operationUUID, assignmentGenerations: assignmentGenerations, mode: mode
        ) { assigned in
            ClusterWorkerPlacementPlan(
                binding: expected, operationUUID: operationUUID, slice: assigned.slice,
                localPlan: try assigned.reconcile(
                    observed: observed, mode: mode, parallelism: parallelism,
                    desired: DesiredRuntimeState(
                        projectName: assigned.slice.mapping.desiredState.projectName,
                        networks: assigned.slice.mapping.desiredState.networks,
                        services: assigned.slice.mapping.desiredState.services, ownedResourceHints: ownedResourceHints
                    )
                ), remoteGates: assigned.scope.remoteGates
            )
        }
    }

    package func withPlacement<Result>(
        binding expected: ClusterAssignmentBinding, operationUUID: UUID,
        assignmentGenerations: [UUID: Int64], mode: MultiServiceReconciliationMode,
        namedVolumeSources: (HostwrightManifest, UUID) -> [String: String] = { _, _ in [:] },
        _ compile: (ClusterAssignedPlacement) throws -> Result
    ) throws -> Result {
        guard let assignment = try assignments.current(project: expected.projectUUID),
              assignment.binding == expected, assignment.clusterOperationUUID == operationUUID else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        let placement = try Self.placement(
            for: ClusterAssignmentPlanningInput(accepted: assignment), assignmentGenerations: assignmentGenerations,
            mode: mode, namedVolumeSources: namedVolumeSources
        )
        let result = try compile(placement)
        guard try assignments.current(project: expected.projectUUID) == assignment else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        return result
    }

    package static func placement(
        for input: ClusterAssignmentPlanningInput, assignmentGenerations: [UUID: Int64], mode: MultiServiceReconciliationMode,
        down: ClusterLifecyclePlanScope.Down? = nil, imageTrustPolicySHA256: String? = nil,
        start: ClusterLifecyclePlanScope.Start? = nil,
        bindMountBaseDirectory: String? = nil,
        endpointSlice: ClusterServiceEndpointSlice? = nil,
        namedVolumeSources: (HostwrightManifest, UUID) -> [String: String] = { _, _ in [:] }
    ) throws -> ClusterAssignedPlacement {
        let manifest = try ManifestValidator.validated(input.inputs.canonicalManifest)
        let placements = try JSONDecoder().decode(
            ClusterPlacementMap.self, from: Data(input.inputs.canonicalPlacementMapJSON.utf8)
        )
        let placementNodes = Set(placements.replicas.map(\.nodeUUID))
        guard placements.projectUUID == input.projectUUID,
              placementNodes.count <= ClusterPlanCommitment.maximumNodes,
              Set(assignmentGenerations.keys) == placementNodes,
              assignmentGenerations[input.nodeUUID] == input.generation,
              assignmentGenerations.values.allSatisfy({ $0 > 0 }),
              try ManifestCanonicalEncoder.encode(manifest) == input.inputs.canonicalManifest else {
            throw ClusterAssignmentStateError.invalidBinding
        }

        let slice = try ManifestRuntimeMapper.mapClusterSlice(
            manifest, placements: placements, nodeUUID: input.nodeUUID, controlNodeUUID: input.controlNodeUUID,
            bindMountBaseDirectory: bindMountBaseDirectory,
            namedVolumeSources: namedVolumeSources(manifest, input.projectUUID), schedulerAdmissionValidated: true
        )
        if let issue = slice.mapping.issues.first(where: { $0.severity == .blocker || $0.severity == .error }) {
            throw ClusterWorkerPlacementPlanError.mappingBlocked(issue.message)
        }
        let graph = try ClusterReplicaActionGraph(
            manifest: manifest, placements: placements, controlNodeUUID: input.controlNodeUUID
        )
        if let endpointSlice {
            let services = ClusterGatewayPlacementValidation.endpointServices(manifest: manifest, graph: graph)
            guard mode == .up, !services.isEmpty, endpointSlice.projectUUID == input.projectUUID,
                  endpointSlice.nodeUUID == input.nodeUUID, endpointSlice.services == services else {
                throw ClusterPlanCommitmentError.confirmationMismatch
            }
        }
        if let down {
            guard mode == .down, down.assignmentUUID == input.assignmentUUID,
                  try graph.downReplicaSchedule().sha256() == down.scheduleSHA256 else {
                throw ClusterPlanCommitmentError.confirmationMismatch
            }
        }
        if let start {
            guard mode == .up, down == nil, start.assignmentUUID == input.assignmentUUID else {
                throw ClusterAssignmentStateError.invalidBinding
            }
        }
        let gates = try graph.lifecycleGates(
            for: input.nodeUUID, projectUUID: input.projectUUID, generations: assignmentGenerations,
            direction: mode == .up ? .start : .teardown, requireRemoteRemoval: mode == .remove
        )
        let scope = ClusterLifecyclePlanScope(
            nodeUUID: input.nodeUUID, assignmentGeneration: input.generation,
            placementMapSHA256: input.inputs.placementMapSHA256, fencingToken: input.fencingToken,
            operationUUID: input.operationUUID, remoteGates: gates, down: down, imageTrustPolicySHA256: imageTrustPolicySHA256, start: start
        )
        return ClusterAssignedPlacement(slice: slice, scope: scope)
    }
}

package enum ClusterWorkerPlacementPlanError: Error, Equatable, Sendable {
    case mappingBlocked(String)
}
