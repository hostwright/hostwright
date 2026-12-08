import Foundation
import HostwrightCluster
import HostwrightCore
import HostwrightManifest
import HostwrightReconciler
import HostwrightState

enum ClusterWorkerSecretStaging {
    static func bindings(
        plan: LifecyclePlan, assignment: ClusterAssignmentBinding, inputs: ClusterAssignmentRecoveryInputs
    ) throws -> [ClusterSecretBindingScope] {
        let manifest = try ManifestValidator.validated(inputs.canonicalManifest)
        let placements = try JSONDecoder().decode(ClusterPlacementMap.self, from: Data(inputs.canonicalPlacementMapJSON.utf8))
        guard let scope = plan.clusterScope, placements.projectUUID == assignment.projectUUID,
              plan.projectResourceUUID == assignment.projectUUID.uuidString.lowercased() else {
            throw ClusterSecretBindingError.bindingMismatch
        }
        let names = Dictionary(uniqueKeysWithValues: manifest.services.map { ($0.name, $0.secretEnv.keys.sorted()) })
        let local = Dictionary(grouping: placements.replicas.filter { $0.nodeUUID == scope.nodeUUID }) {
            $0.placementID(projectUUID: assignment.projectUUID)
        }
        let creates = Dictionary(grouping: plan.nodes.filter { $0.action == .create }, by: \.resourceUUID)
        var bindings: [ClusterSecretBindingScope] = []
        for step in plan.nodes where step.action == .create || step.action == .start {
            guard let placement = step.clusterPlacement, placement.nodeUUID == scope.nodeUUID,
                  let matches = local[placement.placementID.uuidString.lowercased()], matches.count == 1, let replica = matches.first,
                  placement.epoch == replica.epoch, let keys = names[replica.serviceName] else {
                throw ClusterSecretBindingError.bindingMismatch
            }
            guard !keys.isEmpty else { continue }
            if step.action == .start {
                guard let candidates = creates[step.resourceUUID], candidates.count == 1, let create = candidates.first,
                      create.resourceGeneration == step.resourceGeneration, create.clusterPlacement == placement,
                      step.dependencies.contains(create.key) else { throw ClusterSecretBindingError.bindingMismatch }
                continue
            }
            guard let workload = UUID(uuidString: step.resourceUUID) else { throw ClusterSecretBindingError.invalidScope }
            try bindings.append(contentsOf: keys.map { key in
                try ClusterSecretBindingScope(
                    assignmentUUID: assignment.assignmentUUID, projectUUID: assignment.projectUUID, nodeUUID: scope.nodeUUID,
                    workloadUUID: workload, generation: step.resourceGeneration, serviceName: replica.serviceName, name: key
                )
            })
        }
        return bindings.sorted { $0.bindingUUID.uuidString < $1.bindingUUID.uuidString }
    }
}

extension ClusterWorkerLifecyclePlanning {
    package func executeOffer(
        options: LifecycleCLIOptions, offer: ClusterAssignmentOffer, operationUUID: UUID,
        assignmentGenerations: [UUID: Int64], authority: ClusterWorkerAssignmentAuthority,
        imageTrust: ClusterDelegatedImageTrustBundle? = nil, endpointSlice: ClusterServiceEndpointSlice? = nil,
        requireLiveSession: @escaping @Sendable () throws -> Void = {}
    ) async throws -> LifecycleSagaExecutionResult {
        let (binding, _) = try acceptOffer(
            options: options, offer: offer, operationUUID: operationUUID, assignmentGenerations: assignmentGenerations,
            authority: authority, imageTrust: imageTrust, endpointSlice: endpointSlice,
            requireSecretBindings: false, requireLiveSession: requireLiveSession
        )
        return try await executeAccepted(
            options: options, binding: binding, operationUUID: operationUUID,
            assignmentGenerations: assignmentGenerations, authority: authority, endpointSlice: endpointSlice, requireLiveSession: requireLiveSession
        )
    }

    package func stageSecrets(
        options: LifecycleCLIOptions, offer: ClusterAssignmentOffer, operationUUID: UUID,
        assignmentGenerations: [UUID: Int64], authority: ClusterWorkerAssignmentAuthority,
        imageTrust: ClusterDelegatedImageTrustBundle? = nil, endpointSlice: ClusterServiceEndpointSlice? = nil,
        requireLiveSession: @escaping @Sendable () throws -> Void
    ) throws -> ClusterWorkerSecretStageReceipt {
        guard environment.clusterSecretDeliveryEnabled == true else {
            throw HostwrightDiagnostic(code: .secretDenied, message: "Cluster secret delivery is disabled on this worker.")
        }
        guard options.command == .up else { throw ClusterAssignmentStateError.invalidBinding }
        let (binding, secrets) = try acceptOffer(
            options: options, offer: offer, operationUUID: operationUUID, assignmentGenerations: assignmentGenerations,
            authority: authority, imageTrust: imageTrust, endpointSlice: endpointSlice,
            requireSecretBindings: true, requireLiveSession: requireLiveSession
        )
        return ClusterWorkerSecretStageReceipt(
            operationUUID: operationUUID, nodeUUID: authority.nodeUUID, assignmentUUID: binding.assignmentUUID,
            nodePlanSHA256: binding.nodePlanSHA256, bindings: secrets
        )
    }

    private func acceptOffer(
        options: LifecycleCLIOptions, offer: ClusterAssignmentOffer, operationUUID: UUID,
        assignmentGenerations: [UUID: Int64], authority: ClusterWorkerAssignmentAuthority,
        imageTrust: ClusterDelegatedImageTrustBundle?, endpointSlice: ClusterServiceEndpointSlice?, requireSecretBindings: Bool,
        requireLiveSession: @escaping @Sendable () throws -> Void
    ) throws -> (ClusterAssignmentBinding, [ClusterSecretBindingScope]) {
        guard !options.dryRun, let confirmation = options.confirmationPlanSHA256,
              environment.lifecycleScheduler != nil else { throw ClusterAssignmentStateError.invalidAuthority }
        let binding = try offer.confirmed(nodePlanSHA256: confirmation)
        let store = SQLiteStateStore(configuration: try hostwrightStateStoreConfiguration(
            explicitPath: options.stateDatabasePath, environment: environment
        ))
        let journal = ClusterWorkerAssignmentJournal(store: store)
        var intent: OperationGroupRecord?
        var plan: LifecyclePlan?
        if try journal.current(project: offer.projectUUID)?.binding == binding {
            if requireSecretBindings {
                guard let saved = try store.operationGroups.latest(groupIdempotencyKey: confirmation),
                      saved.operationID == operationUUID.uuidString.lowercased(), saved.planHash == confirmation,
                      saved.fencingToken == binding.fencingToken.uuidString.lowercased() else {
                    throw ClusterAssignmentStateError.staleAssignment
                }
                plan = try LifecyclePersistedIntentCodec.decode(saved.intentJSONRedacted)
            }
        } else {
            let planned = try preview(
                options: previewOptions(options), offer: offer, operationUUID: operationUUID,
                assignmentGenerations: assignmentGenerations, authority: authority, imageTrust: imageTrust, endpointSlice: endpointSlice
            )
            guard planned.planSHA256 == confirmation else {
                throw LifecycleCommandRunnerError.confirmationMismatch(expected: planned.planSHA256, provided: confirmation)
            }
            plan = planned
            if options.command == .up { intent = try LifecycleSagaExecutor.acceptedWorkerIntent(planned) }
        }

        let secrets: [ClusterSecretBindingScope]
        if requireSecretBindings {
            guard let plan, plan.command == .up, plan.planSHA256 == confirmation, plan.clusterScope?.nodeUUID == authority.nodeUUID,
                  plan.clusterScope?.operationUUID == operationUUID, plan.clusterScope?.fencingToken == binding.fencingToken,
                  plan.clusterScope?.assignmentGeneration == binding.generation, plan.manifestSHA256 == binding.manifestSHA256,
                  plan.clusterScope?.placementMapSHA256 == binding.placementMapSHA256 else {
                throw ClusterSecretBindingError.bindingMismatch
            }
            secrets = try ClusterWorkerSecretStaging.bindings(plan: plan, assignment: binding, inputs: offer.inputs)
            guard !secrets.isEmpty else { throw ClusterSecretBindingError.invalidScope }
        } else {
            secrets = []
        }
        _ = try journal.accept(
            binding, inputs: offer.inputs, operationUUID: operationUUID, authority: authority, intent: intent, imageTrust: imageTrust,
            requireLiveSession: requireLiveSession
        )
        if requireSecretBindings { try requireLiveSession() }
        return (binding, secrets)
    }
}
