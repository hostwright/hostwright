import Foundation
import HostwrightCore
import HostwrightManifest
import HostwrightNetworking
import HostwrightReconciler
import HostwrightRuntime
import HostwrightState

package struct ClusterWorkerProjectDNS: Sendable {
    private let store: SQLiteStateStore
    private let environment: CLIEnvironment

    package init(store: SQLiteStateStore, environment: CLIEnvironment) {
        self.store = store
        self.environment = environment
    }

    package func refresh(
        _ assignment: ClusterAcceptedAssignment, readyPlacements: Set<UUID>, authorize: @escaping @Sendable () throws -> Void
    ) async throws -> Bool {
        let project = assignment.binding.projectUUID.uuidString.lowercased()
        guard try store.projectDNS.load(projectUUID: project)?.lifecycleState == .available else { return false }
        let journal = ClusterWorkerAssignmentJournal(store: store)
        return try await journal.withPersistedCurrent(assignment) { current in
            try authorize()
            guard let group = try store.operationGroups.latest(groupIdempotencyKey: current.binding.nodePlanSHA256),
                  group.status == .succeeded, group.groupKind == "lifecycle-v1", group.checkpoint == "verified",
                  group.planHash == current.binding.nodePlanSHA256,
                  group.operationID == current.clusterOperationUUID.uuidString.lowercased(),
                  group.fencingToken == current.binding.fencingToken.uuidString.lowercased() else { return false }
            let plan = try LifecyclePersistedIntentCodec.decode(group.intentJSONRedacted)
            guard plan.command == .up, plan.planSHA256 == group.planHash, plan.projectResourceUUID == project,
                  plan.manifestSHA256 == current.binding.manifestSHA256, let scope = plan.clusterScope,
                  scope.nodeUUID == current.nodeUUID, scope.operationUUID == current.clusterOperationUUID,
                  scope.placementMapSHA256 == current.binding.placementMapSHA256,
                  scope.assignmentGeneration == current.binding.generation, scope.fencingToken == current.binding.fencingToken,
                  let provider = [RuntimeProviderSelection.appleCLI, .containerization].first(where: { $0.explicitProviderID == plan.providerID }) else {
                throw ClusterAssignmentStateError.staleAssignment
            }
            let manifest = try ManifestValidator.validated(current.inputs.canonicalManifest)
            let placement = try ClusterSupersededStopPlan.placementMap(current.inputs, project: current.binding.projectUUID)
            let exposed = ClusterGatewayPlacementValidation.readinessServices(in: manifest)
            guard placement.replicas.contains(where: {
                $0.nodeUUID != current.nodeUUID && exposed.contains($0.serviceName)
            }) else { return true }
            let options = LifecycleCLIOptions(
                command: .up, stateDatabasePath: store.path, dryRun: true, runtimeProvider: provider, parallelism: plan.parallelism
            )
            let driver = LifecycleLiveDriver(environment: environment, options: options)
            let prepared = try driver.prepare(options: options, assignment: .init(accepted: current), forDNSRefresh: true)
            guard prepared.projectID == plan.projectID, prepared.projectResourceUUID == project,
                  prepared.projectGeneration == plan.projectGeneration, prepared.manifestSHA256 == plan.manifestSHA256,
                  prepared.providerID == plan.providerID, prepared.providerGeneration == plan.providerGeneration,
                  prepared.capabilitySHA256 == plan.capabilitySHA256, prepared.planFencingToken == group.fencingToken else {
                throw ClusterAssignmentStateError.staleAssignment
            }

            let runtime = try LiveProjectDNSRuntimeDriver(adapter: environment.runtimeAdapterForProvider(prepared.providerID))
            let gatewayServices = Set(manifest.services.filter {
                !ClusterGatewayPlacementValidation.gatewayTCPPortRanges(for: $0).isEmpty
            }.map(\.name))
            let gatewayReady = readyPlacements.intersection(placement.replicas.compactMap { replica -> UUID? in
                guard replica.nodeUUID != current.nodeUUID, gatewayServices.contains(replica.serviceName) else { return nil }
                return UUID(uuidString: replica.placementID(projectUUID: current.binding.projectUUID))
            })
            let bindings: [ProjectDNSHostAccessBinding]
            if gatewayReady.isEmpty {
                bindings = []
            } else {
                let gateway = try await ControlGatewayDNSBindings.currentGateway(preparation: prepared, inventory: runtime.inventory(), store: store)
                bindings = try ControlGatewayDNSBindings.make(manifest: manifest, placement: placement, source: current.nodeUUID,
                    assignment: current.binding.assignmentUUID, ready: gatewayReady, address: gateway.address, subnet: gateway.subnet)
            }
            let helper = try LiveProjectDNSHelperDriver(environment: environment, stateDatabasePath: store.path)
            try await ProjectDNSLifecycleCoordinator.refresh(
                preparation: prepared, observedState: prepared.observedState, planSHA256: plan.planSHA256, store: store,
                helper: helper, runtime: runtime, gatewayBindings: bindings,
                ingressTargets: ClusterIngressTargets(assignment: current, ready: readyPlacements), authorize: authorize
            )
            return true
        }
    }
}
