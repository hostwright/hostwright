import CryptoKit
import Foundation
import HostwrightCore
import HostwrightManifest
import HostwrightNetworking
import HostwrightObservability
import HostwrightPolicy
import HostwrightReconciler
import HostwrightRegistry
import HostwrightRuntime
import HostwrightSecrets
import HostwrightState
import HostwrightStorage

struct ClusterLifecycleExecutionContext: Sendable {
    enum Authority: Sendable {
        case worker(ClusterWorkerAssignmentAuthority)
        case control(ClusterWorkerRemovalAuthority)
    }

    let assignment: ClusterAcceptedAssignment
    let authority: Authority
    var requireRecoveryAuthority: (@Sendable () throws -> Void)? = nil
    var downWave: ClusterAssignedDownWave? = nil
    var controlDown: ClusterControlDownWave? = nil
    var controlEvidence: ClusterControlDependencyEvidence? = nil
    var controlRemoval: ClusterControlRemoval? = nil
    var controlStart: ClusterControlStart? = nil

    var workerAssignment: ClusterAcceptedAssignment? {
        if case .worker = authority { return assignment }
        return nil
    }

    func requireCurrent(store: SQLiteStateStore) throws {
        switch authority {
        case .worker(let session):
            try ClusterWorkerAssignmentJournal(store: store).requireCurrent(assignment, authority: session)
        case .control(let control):
            let journal = ClusterInitialUpJournal(store: store)
            let current = try (controlStart.map {
                try $0.requireAssignment(journal: journal, binding: assignment.binding,
                                         operation: assignment.clusterOperationUUID, authority: control)
            } ?? controlRemoval.map {
                try $0.requireAssignment(journal: journal, binding: assignment.binding,
                                         operation: assignment.clusterOperationUUID, authority: control)
            } ?? controlDown.map {
                try $0.requireAssignment(journal: journal, binding: assignment.binding,
                                         operation: assignment.clusterOperationUUID, authority: control)
            }) ?? journal.requireControlAssignment(binding: assignment.binding, operation: assignment.clusterOperationUUID, authority: control)
            guard current == assignment else { throw ClusterAssignmentStateError.staleAssignment }
        }
    }
}

extension LifecycleLiveDriver {
    func execute(
        compiled: LifecycleCompiledCommand,
        preparation: LifecycleCommandPreparation,
        options: LifecycleCLIOptions
    ) throws -> LifecycleSagaExecutionResult {
        guard compiled.plan.clusterScope == nil else {
            throw ClusterAssignmentStateError.invalidAuthority
        }
        return try execute(compiled: compiled, preparation: preparation, options: options, cluster: nil)
    }

    func execute(
        compiled: LifecycleCompiledCommand, preparation: LifecycleCommandPreparation,
        options: LifecycleCLIOptions, cluster: ClusterLifecycleExecutionContext?
    ) throws -> LifecycleSagaExecutionResult {
        guard (compiled.plan.clusterScope == nil) == (cluster == nil) else {
            throw ClusterAssignmentStateError.invalidAuthority
        }
        if let cluster {
            guard compiled.plan.planSHA256 == cluster.assignment.binding.nodePlanSHA256,
                  compiled.plan.clusterScope?.operationUUID == cluster.assignment.clusterOperationUUID,
                  environment.lifecycleScheduler != nil else {
                throw ClusterAssignmentStateError.invalidAuthority
            }
        }
        let options = options.withOperationIdempotencyKeySHA256(environment.lifecycleOperationIdempotencyKeySHA256)
        let store = SQLiteStateStore(
            configuration: try hostwrightStateStoreConfiguration(
                explicitPath: options.stateDatabasePath,
                environment: environment
            )
        )
        if cluster == nil { try store.migrate() }
        let manifestText = try cluster?.assignment.inputs.canonicalManifest ?? hostwrightReadManifestText(
            path: options.manifestPath,
            environment: environment
        )
        let validated = try hostwrightValidatedManifest(
            text: manifestText,
            teamProfilePath: nil,
            environment: environment
        )
        let executionManifestSHA256 = try cluster?.assignment.binding.manifestSHA256 ?? lifecycleManifestSHA256(
            text: manifestText,
            manifest: validated.manifest
        )
        guard executionManifestSHA256 == preparation.manifestSHA256,
              executionManifestSHA256 == compiled.plan.manifestSHA256 else {
            throw LifecycleCommandRunnerError.confirmationMismatch(
                expected: compiled.plan.manifestSHA256,
                provided: executionManifestSHA256
            )
        }
        let adapter = try environment.runtimeAdapterForProvider(preparation.providerID)
        try lifecyclePreflightDesiredExecution(
            compiled: compiled,
            preparation: preparation,
            options: options,
            environment: environment,
            adapter: adapter,
            store: store,
            manifest: validated.manifest, clusterAssignment: cluster?.workerAssignment
        )
        #if HOSTWRIGHT_TEST_RUNTIME
        let recordedNetwork = try recordingNetworkWorker(
            assignment: cluster?.workerAssignment, manifest: validated.manifest, adapter: adapter,
            store: store, preparation: preparation, environment: environment
        )
        #else
        let recordedNetwork = false
        #endif
        let schedulerSession: LifecycleSchedulerSession?
        if let context = environment.lifecycleScheduler {
            if hasExplicitSchedulerAuthorityValidator {
                try schedulerAuthorityValidator(validated.manifest, compiled, preparation, options)
            }
            let inventory = try hostwrightWaitForAsync { try await adapter.inventory() }
            try LifecycleSchedulerSession.reconcile(
                store: store, projectUUID: preparation.projectResourceUUID,
                providerID: preparation.providerID, inventory: inventory
            )
            schedulerSession = try LifecycleSchedulerSession.admit(
                context: context, store: store, manifest: validated.manifest,
                compiled: compiled, preparation: preparation, options: options,
                providerVersion: inventory.machine.runtimeVersion
            )
        } else {
            try schedulerAuthorityValidator(validated.manifest, compiled, preparation, options)
            schedulerSession = nil
        }
        var schedulerReconciled = false
        defer {
            if !schedulerReconciled, let schedulerSession,
               let inventory = try? hostwrightWaitForAsync({ try await adapter.inventory() }) {
                try? schedulerSession.reconcile(inventory: inventory)
            }
        }
        let recoverySnapshot: DesiredStateRecoverySnapshot?
        if compiled.plan.command == .update {
            guard let snapshot = try store.desiredStates.loadRecoverySnapshot(
                projectID: preparation.projectID
            ) else {
                throw StateStoreError.invalidRecord(
                    "Lifecycle update requires one authoritative healthy desired-state snapshot."
                )
            }
            recoverySnapshot = snapshot
        } else {
            recoverySnapshot = nil
        }
        try cluster?.requireRecoveryAuthority?()
        let now = hostwrightTimestamp()
        try store.desiredStates.saveManifestSnapshot(
            projectID: preparation.projectID,
            manifestPath: cluster?.workerAssignment == nil ? options.manifestPath : nil,
            manifestHash: preparation.manifestSHA256,
            desiredGeneration: preparation.providerGeneration,
            manifest: validated.manifest,
            timestamp: now,
            mutationProvider: preparation.providerID.rawValue,
            projectResourceUUID: cluster == nil ? nil : preparation.projectResourceUUID
        )
        let networkReconciliation:
            NetworkLifecycleReconciliationResult?
        if lifecycleRequiresProjectNetworkProvisioning(
            compiled.plan.command
        ) {
            networkReconciliation = try hostwrightWaitForAsync {
                try cluster?.requireRecoveryAuthority?()
                return try await NetworkLifecycleCoordinator.reconcile(
                    preparation: preparation,
                    planSHA256: compiled.plan.planSHA256,
                    store: store,
                    environment: environment
                )
            }
        } else {
            networkReconciliation = nil
        }
        let projectDNSHelper: LiveProjectDNSHelperDriver?
        let projectDNSRuntime: LiveProjectDNSRuntimeDriver?
        let projectDNSReconciliation:
            ProjectDNSLifecycleReconciliationResult?
        let ingressTargets: ClusterIngressTargets?
        if compiled.plan.command == .up, let cluster, !preparation.ingress.isEmpty {
            ingressTargets = try ClusterIngressTargets(assignment: cluster.assignment, ready: [])
        } else {
            ingressTargets = nil
        }
        let authorizeDNS: @Sendable () throws -> Void = {
            guard ingressTargets != nil else { return }
            try cluster?.requireRecoveryAuthority?()
        }
        let hasPersistedProjectDNS =
            try store.projectDNS.load(
                projectUUID: preparation.projectResourceUUID
            ) != nil
        if !recordedNetwork && (!preparation.desiredState.networks.isEmpty ||
            !preparation.ingress.isEmpty || hasPersistedProjectDNS) {
            let helper = try LiveProjectDNSHelperDriver(
                environment: environment,
                stateDatabasePath: options.stateDatabasePath
            )
            let runtime = LiveProjectDNSRuntimeDriver(
                adapter: adapter
            )
            projectDNSHelper = helper
            projectDNSRuntime = runtime
            if lifecycleRequiresProjectDNSProvisioning(
                compiled.plan.command
            ) {
                projectDNSReconciliation =
                    try hostwrightWaitForAsync {
                        try cluster?.requireRecoveryAuthority?()
                        return try await ProjectDNSLifecycleCoordinator
                            .reconcile(
                                preparation: preparation,
                                planSHA256:
                                    compiled.plan.planSHA256,
                                store: store,
                                helper: helper,
                                runtime: runtime, ingressTargets: ingressTargets, authorize: authorizeDNS
                            )
                    }
            } else {
                projectDNSReconciliation = nil
            }
        } else {
            projectDNSHelper = nil
            projectDNSRuntime = nil
            projectDNSReconciliation = nil
        }
        let storageReconciliation:
            StorageLifecycleReconciliationResult?
        if lifecycleRequiresNamedVolumeProvisioning(
            compiled.plan.command
        ) {
            storageReconciliation = try hostwrightWaitForAsync {
                try cluster?.requireRecoveryAuthority?()
                return try await StorageLifecycleCoordinator
                    .reconcileNamedVolumes(
                        manifest: validated.manifest,
                        preparation: preparation,
                        compiled: compiled,
                        planSHA256: compiled.plan.planSHA256,
                        timeoutSeconds: options.timeoutSeconds,
                        store: store,
                        environment: environment,
                        cluster: cluster
                    )
            }
        } else {
            storageReconciliation = nil
        }
        let recoveryStateJSONRedacted = try recoverySnapshot.map(
            lifecycleRecoveryStateJSONRedacted
        )
        let groupIdempotencyKey = cluster == nil
            ? options.operationIdempotencyKeySHA256 ?? compiled.plan.planSHA256 : compiled.plan.planSHA256
        let operationFencingToken = options.operationIdempotencyKeySHA256.map {
            HostwrightResourceUUID.legacy(
                kind: "lifecycle-fencing",
                identifier: $0
            )
        } ?? preparation.planFencingToken
        let operationID = cluster?.assignment.clusterOperationUUID.uuidString.lowercased() ?? HostwrightResourceUUID.legacy(
            kind: "lifecycle-operation",
            identifier: groupIdempotencyKey
        )
        let groupID = HostwrightResourceUUID.legacy(
            kind: "lifecycle-group",
            identifier: groupIdempotencyKey
        )
        try lifecyclePersistDesiredImageLocks(
            plan: compiled.plan,
            desiredServicesByNodeKey:
                compiled.desiredServicesByNodeKey,
            groupID: groupID,
            store: store,
            timestamp: now
        )
        try store.observedStates.saveSnapshot(
            snapshotID: HostwrightResourceUUID.generate(),
            projectID: preparation.projectID,
            observedState: preparation.observedState,
            runtimeAdapter: preparation.providerID.rawValue,
            parserVersion: "phase04-lifecycle-v1",
            rawOutputHash: nil,
            redactedSummary: "phase04.lifecycle.prepare",
            observedAt: now
        )

        let state = LifecycleRuntimeExecutionState(
            projectID: preparation.projectID,
            providerID: preparation.providerID,
            capabilitySHA256: preparation.capabilitySHA256,
            desiredState: preparation.desiredState,
            observedState: preparation.observedState,
            bindings: Dictionary(
                uniqueKeysWithValues: preparation.resourceBindings.map { ($0.identity, $0) }
            ),
            desiredByNode: compiled.desiredServicesByNodeKey
        )
        let probeStore = LifecycleProbeCheckpointStore(store: store)
        let validator = LifecycleLiveValidator(
            adapter: adapter,
            state: state,
            store: store,
            groupIdempotencyKey: groupIdempotencyKey
        )
        let effects = LifecycleLiveEffects(
            adapter: adapter,
            state: state,
            store: store,
            probeStore: probeStore,
            environment: environment,
            recordingWorker: cluster?.workerAssignment != nil && environment.clusterWorkerResetRuntimeMode.allowsRecordingInventory,
            schedulerActivationValidator: { node in
                if let assignment = cluster?.workerAssignment, validated.manifest.imageTrust != nil {
                    let name = compiled.desiredServicesByNodeKey[node.key]?.logicalServiceName ?? node.serviceName
                    guard let service = validated.manifest.services.first(where: { $0.name == name }) else {
                        throw ClusterDelegatedImageTrustError.bindingMismatch
                    }
                    try ClusterWorkerImageTrust.requireCurrent(
                        services: [service], assignment: assignment, plan: compiled.plan, store: store
                    )
                }
                if let schedulerSession {
                    try schedulerSession.validate(node: node)
                } else if hasExplicitSchedulerAuthorityValidator {
                    try schedulerAuthorityValidator(validated.manifest, compiled, preparation, options)
                } else {
                    throw RuntimeAdapterError.mutationUnavailableByPolicy(lifecycleSchedulerAuthorityUnavailableMessage)
                }
            }
        )
        let hasPersistedServiceTunnels =
            !(try store.serviceTunnels.listRecoverable(
                projectUUID: preparation.projectResourceUUID
            )).isEmpty
        let serviceTunnelFinalizer:
            LifecycleServiceTunnelFinalizer?
        if !preparation.tunnelDeclarations.isEmpty ||
            hasPersistedServiceTunnels {
            serviceTunnelFinalizer =
                try LifecycleServiceTunnelFinalizer(
                    preparation: preparation,
                    timeoutSeconds: options.timeoutSeconds,
                    store: store,
                    helper: LiveServiceTunnelHelperDriver(
                        environment: environment,
                        stateDatabasePath:
                            options.stateDatabasePath
                    )
                )
        } else {
            serviceTunnelFinalizer = nil
        }
        let lifecycleFinalizer = LifecycleCompositeFinalizer(
            dependent: serviceTunnelFinalizer,
            ownership: LifecycleOwnershipFinalizer(
                store: store,
                adapter: adapter
            )
        )
        let executor = LifecycleSagaExecutor(
            store: store,
            effects: effects,
            validator: validator,
            recoveryStateJSONRedacted: recoveryStateJSONRedacted,
            finalizer: lifecycleFinalizer
        )
        let result = try hostwrightWaitForAsync {
            if let cluster {
                switch cluster.authority {
                case .worker(let session):
                    return try await executor.executeAssigned(
                        plan: compiled.plan, binding: cluster.assignment.binding, authority: session,
                        groupID: groupID, lockOwner: "hostwright-worker:\(operationID)", downWave: cluster.downWave
                    )
                case .control(let control):
                    guard let authorize = cluster.requireRecoveryAuthority else { throw ClusterAssignmentStateError.invalidAuthority }
                    return try await executor.executeControlAssignment(
                        plan: compiled.plan, binding: cluster.assignment.binding, authority: control,
                        groupID: groupID, lockOwner: "hostwright-control:\(operationID)", down: cluster.controlDown,
                        controlEvidence: cluster.controlEvidence, removal: cluster.controlRemoval, start: cluster.controlStart, authorize: authorize
                    )
                }
            }
            return try await executor.execute(
                plan: compiled.plan,
                operationID: operationID,
                groupID: groupID,
                fencingToken: operationFencingToken,
                lockOwner: "hostwright-cli:\(operationID)",
                groupIdempotencyKey: groupIdempotencyKey
            )
        }
        if result.status == .compensated, let recoverySnapshot {
            try lifecycleRestoreHealthyDesiredState(
                recoverySnapshot,
                sourcePlan: compiled.plan,
                store: store
            )
        }
        let manifestDeclaresNamedVolumes =
            !validated.manifest.volumes.isEmpty
        if result.status == .succeeded ||
            result.status == .alreadySucceeded {
            if compiled.plan.command != .remove,
               (
                   !preparation.desiredState.networks.isEmpty ||
                       !preparation.ingress.isEmpty
               ),
               let projectDNSHelper,
               let projectDNSRuntime {
                let freshObserved = try hostwrightWaitForAsync {
                    try await lifecycleProjectDNSRefreshObservation(
                        adapter: adapter,
                        preparation: preparation,
                        store: store
                    )
                }
                guard freshObserved.adapterMetadata?.providerID ==
                        preparation.providerID,
                      freshObserved.capabilitySHA256 ==
                        preparation.capabilitySHA256 else {
                    throw HostwrightDiagnostic(
                        code: .runtimeUnavailable,
                        message:
                            "Project DNS ready-record refresh refused stale provider observation."
                    )
                }
                try hostwrightWaitForAsync {
                    try await ProjectDNSLifecycleCoordinator
                        .refresh(
                            preparation: preparation,
                            observedState: freshObserved,
                            planSHA256:
                                compiled.plan.planSHA256,
                            store: store,
                            helper: projectDNSHelper,
                            runtime: projectDNSRuntime, ingressTargets: ingressTargets, authorize: authorizeDNS
                        )
                }
            }
            if manifestDeclaresNamedVolumes && (cluster == nil || compiled.plan.command != .remove) &&
                lifecycleRequiresNamedVolumeDetach(
                compiled.plan.command
                ) {
                let quiescenceProof = try hostwrightWaitForAsync {
                    try lifecycleStorageQuiescenceProof(
                        inventory: try await adapter.inventory(),
                        preparation: preparation,
                        compiled: compiled
                    )
                }
                try hostwrightWaitForAsync {
                    try await StorageLifecycleCoordinator
                        .detachNamedVolumes(
                            preparation: preparation,
                            compiled: compiled,
                            planSHA256:
                                compiled.plan.planSHA256,
                            timeoutSeconds:
                                options.timeoutSeconds,
                            quiescenceProof:
                                quiescenceProof,
                            store: store,
                            environment: environment
                        )
                }
            }
            if manifestDeclaresNamedVolumes && cluster == nil &&
                compiled.plan.command == .remove {
                try hostwrightWaitForAsync {
                    try await StorageLifecycleCoordinator
                        .applyReclaimPolicies(
                            manifest: validated.manifest,
                            preparation: preparation,
                            planSHA256:
                                compiled.plan.planSHA256,
                            timeoutSeconds:
                                options.timeoutSeconds,
                            stateDatabasePath:
                                options.stateDatabasePath,
                            output: options.output,
                            environment: environment
                        )
                }
            }
            if compiled.plan.command == .remove, cluster == nil || recordedNetwork {
                try cluster?.requireRecoveryAuthority?()
                try cluster?.requireCurrent(store: store)
                if let projectDNSHelper,
                   let projectDNSRuntime {
                    try hostwrightWaitForAsync {
                        try await ProjectDNSLifecycleCoordinator
                            .remove(
                                preparation: preparation,
                                planSHA256:
                                    compiled.plan.planSHA256,
                                store: store,
                                helper: projectDNSHelper,
                                runtime: projectDNSRuntime
                            )
                    }
                }
                try hostwrightWaitForAsync {
                    try await NetworkLifecycleCoordinator
                        .removeNetworks(
                            networkUUIDs: nil,
                            preparation: preparation,
                            planSHA256:
                                compiled.plan.planSHA256,
                            store: store,
                            environment: environment
                        )
                }
            }
        } else if result.status == .compensated,
                  manifestDeclaresNamedVolumes,
                  let storageReconciliation,
                  !storageReconciliation
                    .newlyAttachedIDs.isEmpty {
            let quiescenceProof = try hostwrightWaitForAsync {
                try lifecycleStorageQuiescenceProof(
                    inventory: try await adapter.inventory(),
                    preparation: preparation,
                    compiled: compiled
                )
            }
            try hostwrightWaitForAsync {
                try await StorageLifecycleCoordinator
                    .detachNamedVolumes(
                        preparation: preparation,
                        compiled: compiled,
                        planSHA256:
                            compiled.plan.planSHA256,
                        timeoutSeconds:
                            options.timeoutSeconds,
                        quiescenceProof:
                            quiescenceProof,
                        onlyAttachmentIDs: Set(
                            storageReconciliation
                                .newlyAttachedIDs
                        ),
                        store: store,
                        environment: environment
                    )
            }
        }
        if result.status == .compensated,
           let projectDNSReconciliation,
           let projectDNSHelper,
           let projectDNSRuntime {
            try hostwrightWaitForAsync {
                try await ProjectDNSLifecycleCoordinator
                    .compensateNewlyCreated(
                        projectDNSReconciliation,
                        preparation: preparation,
                        planSHA256:
                            compiled.plan.planSHA256,
                        store: store,
                        helper: projectDNSHelper,
                        runtime: projectDNSRuntime
                    )
            }
        }
        if result.status == .compensated,
           let networkReconciliation,
           !networkReconciliation
            .newlyCreatedNetworkUUIDs.isEmpty {
            try hostwrightWaitForAsync {
                try await NetworkLifecycleCoordinator
                    .removeNetworks(
                        networkUUIDs: Set(
                            networkReconciliation
                                .newlyCreatedNetworkUUIDs
                        ),
                        preparation: preparation,
                        planSHA256:
                            compiled.plan.planSHA256,
                        store: store,
                        environment: environment
                    )
            }
        }
        if let schedulerSession {
            try schedulerSession.reconcile(inventory: hostwrightWaitForAsync { try await adapter.inventory() })
        }
        schedulerReconciled = true
        return result
    }
}

func lifecyclePersistDesiredImageLocks(
    plan: LifecyclePlan,
    desiredServicesByNodeKey: [String: DesiredRuntimeService],
    groupID: String,
    store: SQLiteStateStore,
    timestamp: String
) throws {
    var persistedResourceUUIDs = Set<String>()
    for node in plan.nodes.sorted(by: { $0.key < $1.key }) {
        guard !persistedResourceUUIDs.contains(node.resourceUUID),
              let service = desiredServicesByNodeKey[node.key],
              let plannedLock = service.imageLock else { continue }
        let nodeUUID = node.clusterPlacement?.nodeUUID
        let lock = try nodeUUID.map { try plannedLock.bound(to: $0) } ?? plannedLock
        if let existing = try store.imageDigestLocks.load(
            planSHA256: plan.planSHA256,
            resourceUUID: node.resourceUUID,
            stateKind: .desired
        ) {
            guard existing.projectID == plan.projectID,
                  existing.resourceUUID == node.resourceUUID,
                  existing.serviceName == service.logicalServiceName,
                  existing.replicaIndex == service.replicaIndex,
                  existing.stateKind == .desired,
                  try (nodeUUID.map { try existing.lock.bound(to: $0) } ?? existing.lock) == lock,
                  existing.providerGeneration == plan.providerGeneration,
                  existing.planSHA256 == plan.planSHA256,
                  existing.observationSHA256 == nil else {
                throw StateStoreError.invalidRecord(
                    "Existing desired image digest lock does not match the exact repeated lifecycle plan."
                )
            }
            persistedResourceUUIDs.insert(node.resourceUUID)
            continue
        }
        let record = ImageDigestLockRecord(
            id: HostwrightResourceUUID.legacy(
                kind: "image-digest-lock-desired",
                identifier: "\(plan.planSHA256):\(node.resourceUUID)"
            ),
            projectID: plan.projectID,
            resourceUUID: node.resourceUUID,
            serviceName: service.logicalServiceName,
            replicaIndex: service.replicaIndex,
            stateKind: .desired,
            lock: lock,
            providerGeneration: plan.providerGeneration,
            planSHA256: plan.planSHA256,
            operationGroupID: groupID,
            observationSHA256: nil,
            createdAt: timestamp,
            updatedAt: timestamp
        )
        try store.imageDigestLocks.save(record)
        persistedResourceUUIDs.insert(node.resourceUUID)
    }
}

#if HOSTWRIGHT_TEST_RUNTIME
/// The VM must approve every remote gateway route before recording a network.
package protocol RecordingGatewayProviding: RuntimeAdapter {
    func approvesOutbound(assignment: ClusterAcceptedAssignment, manifest: HostwrightManifest, services: Set<String>) -> Bool
}

private func recordingNetworkWorker(
    assignment: ClusterAcceptedAssignment?, manifest: HostwrightManifest, adapter: any RuntimeAdapter,
    store: SQLiteStateStore, preparation: LifecycleCommandPreparation, environment: CLIEnvironment
) throws -> Bool {
    guard environment.clusterWorkerResetRuntimeMode.allowsRecordingInventory, let assignment,
          !preparation.desiredState.networks.isEmpty || !preparation.ingress.isEmpty else { return false }
    let inventory = try hostwrightWaitForAsync { try await adapter.inventory() }
    guard inventory.authority == .testRecordingRuntimeLedger,
          try store.projectDNS.load(projectUUID: preparation.projectResourceUUID) == nil,
          manifest.services.allSatisfy({ $0.networkPolicy == nil && $0.hostAccess.isEmpty && $0.publishedSockets.isEmpty }) else {
        throw RuntimeAdapterError.mutationUnavailableByPolicy("Recording workers cannot manage host DNS or network policy.")
    }
    let placement = try ClusterSupersededStopPlan.placementMap(assignment.inputs, project: assignment.binding.projectUUID)
    let exposed = ClusterGatewayPlacementValidation.readinessServices(in: manifest)
    let remote = Set(placement.replicas.filter {
        $0.nodeUUID != assignment.nodeUUID && exposed.contains($0.serviceName)
    }.map(\.serviceName))
    guard placement.replicas.contains(where: { $0.nodeUUID == assignment.controlNodeUUID }),
          placement.replicas.contains(where: { $0.nodeUUID == assignment.nodeUUID && exposed.contains($0.serviceName) }),
          remote.isEmpty || (adapter as? any RecordingGatewayProviding)?.approvesOutbound(
            assignment: assignment, manifest: manifest, services: remote) == true else {
        throw RuntimeAdapterError.mutationUnavailableByPolicy("Recording workers require a separate outbound DNS gateway.")
    }
    return true
}
#endif
