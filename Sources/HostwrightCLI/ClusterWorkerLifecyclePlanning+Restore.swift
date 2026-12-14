import HostwrightManifest
import HostwrightReconciler
import HostwrightRuntime
import HostwrightState

extension ClusterWorkerLifecyclePlanning {
    func restoreAssigned(
        _ plan: LifecyclePlan, options: LifecycleCLIOptions, input: ClusterAssignmentPlanningInput,
        slice: ClusterPlacementSlice, forDNSRefresh: Bool = false
    ) throws -> (LifecycleCompiledCommand, LifecycleCommandPreparation) {
        let driver = LifecycleLiveDriver(environment: environment, options: options)
        let fresh = try driver.prepare(options: options, assignment: input, forDNSRefresh: forDNSRefresh)
        guard fresh.projectID == plan.projectID, fresh.projectResourceUUID == plan.projectResourceUUID,
              fresh.projectGeneration == plan.projectGeneration, fresh.providerID == plan.providerID,
              fresh.providerGeneration == plan.providerGeneration, fresh.capabilitySHA256 == plan.capabilitySHA256,
              fresh.manifestSHA256 == plan.manifestSHA256 else { throw ClusterAssignmentStateError.invalidBinding }
        let placements = try slice.ownershipPlacements()
        func desiredByNode(_ preparation: LifecycleCommandPreparation) throws -> [String: DesiredRuntimeService] {
            let services = Dictionary(grouping: preparation.desiredState.services) { placements[$0.identity]?.placementID }
            var desired: [String: DesiredRuntimeService] = [:]
            for node in plan.nodes where node.desiredSpecificationJSONRedacted != "{}" {
                guard let placement = node.clusterPlacement,
                      let candidates = services[placement.placementID], candidates.count == 1,
                      let service = candidates.first, placements[service.identity] == placement else {
                    throw ClusterAssignmentStateError.invalidBinding
                }
                desired[node.key] = service
            }
            return desired
        }
        let initial = LifecycleCompiledCommand(plan: plan, desiredServicesByNodeKey: try desiredByNode(fresh), localImageRequirements: [])
        let prepared = try LifecycleImageLockBinder.bind(
            preparation: fresh, initialCompiled: initial, options: options, resolve: driver.localImageEvidence
        )
        let desired = try desiredByNode(prepared)
        for node in plan.nodes {
            let specification = try desired[node.key].map(LifecycleRevisionCodec.redactedDesiredJSON(for:)) ?? "{}"
            guard try node.matchesDesiredSpecification(specification) else { throw ClusterAssignmentStateError.invalidBinding }
        }
        return (LifecycleCompiledCommand(plan: plan, desiredServicesByNodeKey: desired, localImageRequirements: []), prepared)
    }
}
