import Foundation
import HostwrightRuntime
import HostwrightSecrets
import HostwrightState
@preconcurrency import Security

package struct ClusterWorkerReset: @unchecked Sendable {
    package typealias RuntimeResolver = @Sendable (RuntimeProviderID) throws -> any RuntimeAdapter

    package enum RuntimeMode: Equatable, Sendable {
        case production
        #if HOSTWRIGHT_TEST_RUNTIME
        case isolatedRecording
        #endif

        package var allowsRecordingInventory: Bool {
            #if HOSTWRIGHT_TEST_RUNTIME
            self == .isolatedRecording
            #else
            false
            #endif
        }
    }

    private let store: SQLiteStateStore
    private let repository: ClusterWorkerResetRepository
    private let isolatedKeychain: SecKeychain?
    private let runtimeMode: RuntimeMode

    package init(store: SQLiteStateStore, keychain: SecKeychain? = nil, runtimeMode: RuntimeMode = .production) {
        self.store = store
        repository = ClusterWorkerResetRepository(store: store)
        isolatedKeychain = keychain
        self.runtimeMode = runtimeMode
    }

    package func preview() throws -> ClusterWorkerResetRepository.Plan {
        try repository.preview()
    }

    package func confirmOffline(
        planSHA256: String, runtime: @escaping RuntimeResolver
    ) async throws -> ClusterWorkerResetRepository.Reset {
        try await StateUpgradeService(store: store).withSerializedLifecycleMutation(lockWaitMilliseconds: 30_000) {
            let reset = try repository.stageOffline(confirmation: planSHA256)
            if reset.completed { return reset }
            return try await execute(reset, runtime: runtime)
        }
    }

    package func stageRemoval(
        _ intent: ClusterWorkerRemovalIntent, authenticatedControl: ClusterCertificatePeer, now: Date = Date(),
        lockWaitMilliseconds: Int = 30_000, requireRunProofAck: Bool = false
    ) throws -> ClusterWorkerResetRepository.Reset {
        try intent.validate()
        let timestamp = UInt64(try ClusterEnrollmentToken.milliseconds(now))
        guard authenticatedControl.identity == (try ClusterCertificateIdentity(
            clusterID: ClusterID(uuid: intent.clusterUUID), nodeID: ClusterNodeID(uuid: intent.controlNodeUUID),
            role: .nodeAgentClient, generation: ClusterCertificateGeneration(UInt64(intent.authorityGeneration))
        )), authenticatedControl.authorityCertificateSHA256 == intent.authoritySHA256,
           authenticatedControl.notValidBeforeMilliseconds <= timestamp,
           timestamp < authenticatedControl.notValidAfterMilliseconds else {
            throw ClusterWorkerResetError.removalAuthorityMismatch
        }
        return try StateUpgradeService(store: store).withSerializedLifecycleMutation(lockWaitMilliseconds: lockWaitMilliseconds) {
            try Task.checkCancellation()
            return try repository.stageRemoval(intent, requireRunProofAck: requireRunProofAck)
        }
    }

    package func resumePending(runtime: @escaping RuntimeResolver) async throws -> ClusterWorkerResetRepository.Reset? {
        guard let pending = try repository.status(), !pending.completed, try !repository.awaitingRunProofAck() else { return nil }
        return try await StateUpgradeService(store: store).withSerializedLifecycleMutation(lockWaitMilliseconds: 30_000) {
            guard try repository.status() == pending else { return nil }
            return try await execute(pending, runtime: runtime)
        }
    }

    func prepareRunRemovalProof(
        _ intent: ClusterWorkerRemovalIntent, reset: ClusterWorkerResetRepository.Reset,
        references: [ClusterRunRemovalProof.Reference], runtime: @escaping RuntimeResolver
    ) async throws -> ClusterRunRemovalProof {
        try await StateUpgradeService(store: store).withSerializedLifecycleMutation(lockWaitMilliseconds: 30_000) {
            if let existing = try repository.runRemovalProof(for: intent) {
                try existing.requireRequestedRuns(references)
                return existing
            }
            let inventory = try await stopWorkloads(reset, runtime: runtime)
            try revokeRunSecrets(reset)
            var fencedAbsence: [ClusterRunRemovalProof.Reference: ClusterWorkerRunJournal.Receipt] = [:]
            let targets = try repository.runRemovalAbsenceTargets(reset, references: references)
            if !targets.isEmpty {
                guard let native = try runtime(.appleContainerization) as? AppleContainerizationRuntimeAdapter else {
                    throw ClusterWorkerResetError.cleanupIncomplete
                }
                for reference in targets {
                    guard let context = reference.nativeScope, let identifier = reference.nativeResourceIdentifier else {
                        throw ClusterWorkerResetError.cleanupIncomplete
                    }
                    let observed = try await native.observeAfterRunCreateDeadline(
                        .init(resourceIdentifier: identifier, dispatchDeadlineMilliseconds: context.dispatchDeadlineMilliseconds),
                        expectedCapabilitySHA256: context.capabilitySHA256)
                    fencedAbsence[reference] = try repository.verifyRunRemovalAbsence(reset, reference: reference, inventory: observed)
                }
            }
            return try repository.prepareRunRemovalProof(reset, references: references, inventory: inventory, fencedAbsence: fencedAbsence)
        }
    }

    func acknowledgeRunRemovalProof(_ proof: ClusterRunRemovalProof, reset: ClusterWorkerResetRepository.Reset) throws {
        if !reset.completed { try repository.acknowledgeRunRemovalProof(proof, reset: reset) }
    }

    private func execute(
        _ reset: ClusterWorkerResetRepository.Reset, runtime: RuntimeResolver
    ) async throws -> ClusterWorkerResetRepository.Reset {
        let runInventory = try await stopWorkloads(reset, runtime: runtime)
        try revokeReplicaSecrets(reset)
        try revokeRunSecrets(reset)
        while true {
            try Task.checkCancellation()
            let owners = try repository.credentialOwners(for: reset)
            if owners.isEmpty { break }
            try requireCredentialStore()
            let keychain = try isolatedKeychain.map(ClusterCertificateKeychainStore.init(keychain:))
                ?? ClusterCertificateKeychainStore.productionDefault()
            for owner in owners {
                try Task.checkCancellation()
                try keychain.removeWorkerCredentialPair(
                    clusterID: ClusterID(uuid: reset.clusterUUID), nodeID: ClusterNodeID(uuid: reset.nodeUUID),
                    generation: ClusterCertificateGeneration(UInt64(owner.generation)), owner: owner.id
                )
                try repository.recordCredentialRemoval(owner, reset: reset)
            }
        }
        try repository.finish(reset, runInventory: runInventory)
        guard let completed = try repository.status(), completed.id == reset.id, completed.completed else {
            throw ClusterWorkerResetError.cleanupIncomplete
        }
        return completed
    }

    private func revokeReplicaSecrets(_ reset: ClusterWorkerResetRepository.Reset) throws {
        while let scope = try repository.prepareSecretRemoval(for: reset) {
            try Task.checkCancellation()
            try requireCredentialStore()
            let reference = try ClusterWorkerSecretItem.reference(scope.bindingUUID)
            let keychain = isolatedKeychain.map { MacOSKeychainSecretStore(keychain: $0) } ?? MacOSKeychainSecretStore()
            do {
                try keychain.delete(reference: reference, expectedItemID: scope.bindingUUID)
            } catch SecretStoreError.notFound {
                // A prior attempt may have removed the item before recording its receipt.
            }
            try repository.recordSecretRemoval(scope, reset: reset)
        }
    }

    private func revokeRunSecrets(_ reset: ClusterWorkerResetRepository.Reset) throws {
        while let binding = try repository.prepareRunSecretRemoval(for: reset) {
            try Task.checkCancellation()
            guard let isolatedKeychain else { throw ClusterWorkerResetError.cleanupIncomplete }
            let storage = MacOSKeychainSecretStore(keychain: isolatedKeychain)
            do {
                try storage.delete(reference: ClusterRunSecretItem.reference(binding), expectedItemID: binding.storageUUID)
            } catch SecretStoreError.notFound {
                // A prior delete can have succeeded before the reset journal was updated.
            }
            try repository.recordRunSecretRemoval(binding, reset: reset)
        }
    }

    private func stopWorkloads(
        _ reset: ClusterWorkerResetRepository.Reset, runtime: RuntimeResolver
    ) async throws -> RuntimeInventory? {
        let plan = try repository.pendingPlan(for: reset)
        let grouped = Dictionary(grouping: plan.targets, by: \.ownership.providerID)
        var runInventory: RuntimeInventory?
        for provider in grouped.keys.sorted(by: { $0.rawValue < $1.rawValue }) {
            let adapter = try runtime(provider)
            let capabilities = try await adapter.capabilitySnapshot()
            guard capabilities.descriptor.providerID == provider else { throw ClusterWorkerResetError.cleanupIncomplete }
            for target in grouped[provider, default: []] {
                try Task.checkCancellation()
                if let run = target.run {
                    guard let native = adapter as? AppleContainerizationRuntimeAdapter,
                          run.context.capabilitySHA256 == capabilities.canonicalSHA256 else {
                        throw ClusterWorkerResetError.cleanupIncomplete
                    }
                    try await removeRun(target, context: run.context, reset: reset, runtime: native)
                    let after = try await native.passiveInventory(expectedCapabilitySHA256: capabilities.canonicalSHA256)
                    guard try target.matchingRunContainer(in: after) == nil else { throw ClusterWorkerResetError.cleanupIncomplete }
                    runInventory = after
                    continue
                }
                guard try Self.isRunning(target, in: await adapter.inventory(), mode: runtimeMode, confirmStopped: {
                    try repository.confirmsRecordedStop(target, reset: reset, stoppedFence: $0)
                }) else { continue }
                let ownership = target.ownership
                let context = RuntimeMutationContext(
                    providerID: provider, capabilitySHA256: capabilities.canonicalSHA256,
                    operationID: reset.id.uuidString.lowercased(), resourceUUID: ownership.resourceUUID,
                    resourceGeneration: ownership.resourceGeneration, projectResourceUUID: ownership.projectUUID,
                    projectGeneration: ownership.projectGeneration, providerGeneration: ownership.providerGeneration,
                    fencingToken: ownership.fencingToken
                )
                _ = try await adapter.execute(
                    PlannedRuntimeAction(kind: .stop, identity: target.identity, resourceIdentifier: target.resourceIdentifier,
                                         isDestructive: true, summary: "Stop the confirmed worker-owned replica."),
                    confirmation: RuntimeMutationConfirmation(confirmed: true, reason: "Confirmed worker reset",
                                                              planHash: reset.planSHA256, context: context)
                )
                guard try !Self.isRunning(target, in: await adapter.inventory(), mode: runtimeMode) else {
                    throw ClusterWorkerResetError.cleanupIncomplete
                }
            }
        }
        return runInventory
    }

    private func removeRun(
        _ target: ClusterWorkerResetRepository.Target, context: RuntimeMutationContext,
        reset: ClusterWorkerResetRepository.Reset, runtime: AppleContainerizationRuntimeAdapter
    ) async throws {
        let before = try await runtime.passiveInventory(expectedCapabilitySHA256: context.capabilitySHA256)
        guard let initial = try target.matchingRunContainer(in: before) else { return }
        guard let instance = UUID(uuidString: initial.runtimeID), initial.lifecycle != .unknown else {
            throw ClusterWorkerResetError.cleanupIncomplete
        }
        let request = ContainerizationHelperInstancePayload(resourceIdentifier: target.resourceIdentifier,
            runtimeInstanceUUID: instance, expectedOwnership: target.ownership)
        let confirmation = RuntimeMutationConfirmation(confirmed: true, reason: "Confirmed worker Run cleanup",
            planHash: reset.planSHA256, context: context)
        let inherited = RuntimeActivationAuthority.validator
        let authorize: @Sendable () throws -> Void = {
            try inherited?()
            _ = try repository.pendingPlan(for: reset)
        }
        try await RuntimeActivationAuthority.$validator.withValue(authorize) {
            var observed = initial
            var inventory = before
            if initial.lifecycle == .running {
                _ = try await runtime.stopExactRunningInstance(request, identity: target.identity, confirmation: confirmation)
                inventory = try await runtime.passiveInventory(expectedCapabilitySHA256: context.capabilitySHA256)
                guard let current = try target.matchingRunContainer(in: inventory) else { return }
                guard current.runtimeID == initial.runtimeID, [.stopped, .exited].contains(current.lifecycle) else {
                    throw ClusterWorkerResetError.cleanupIncomplete
                }
                observed = current
            }
            if observed.lifecycle == .exited {
                try authorize()
                try repository.recordRunExit(target, reset: reset, inventory: inventory)
            }
            _ = try await runtime.deleteExactInactiveInstance(request, identity: target.identity, confirmation: confirmation)
        }
    }

    private func requireCredentialStore() throws {
        guard !runtimeMode.allowsRecordingInventory || isolatedKeychain != nil else {
            throw ClusterWorkerResetError.cleanupIncomplete
        }
    }

    static func isRunning(
        _ target: ClusterWorkerResetRepository.Target, in inventory: RuntimeInventory, mode: RuntimeMode = .production,
        confirmStopped: (String) throws -> Bool = { _ in false }
    ) throws -> Bool {
        let provider = target.ownership.providerID
        let authorized = switch inventory.authority {
        case .appleContainerCLIRuntimeList: provider == .appleContainerCLI
        case .appleContainerizationRuntimeList: provider == .appleContainerization
        #if HOSTWRIGHT_TEST_RUNTIME
        case .testRecordingRuntimeLedger: mode == .isolatedRecording && provider == .appleContainerCLI
        #endif
        case .incomplete: false
        }
        guard authorized else { throw ClusterWorkerResetError.cleanupIncomplete }
        let matches = inventory.containers.filter {
            $0.ownership?.resourceUUID == target.ownership.resourceUUID || $0.name == target.resourceIdentifier
                || $0.runtimeID == target.resourceIdentifier
        }
        guard let container = matches.first else { return false }
        guard matches.count == 1, let observed = container.ownership,
              container.name == target.resourceIdentifier || container.runtimeID == target.resourceIdentifier else {
            throw ClusterWorkerResetError.cleanupIncomplete
        }
        if observed != target.ownership {
            // Recording replaces the owner fence on Down. This exception can
            // prove inactivity only and must never authorize a runtime mutation.
            #if HOSTWRIGHT_TEST_RUNTIME
            let owner = target.ownership
            guard mode.allowsRecordingInventory, inventory.authority == .testRecordingRuntimeLedger,
                  container.lifecycle == .stopped,
                  observed == RuntimeInventoryOwnershipEvidence(
                    resourceUUID: owner.resourceUUID, projectUUID: owner.projectUUID,
                    resourceGeneration: owner.resourceGeneration, projectGeneration: owner.projectGeneration,
                    providerID: owner.providerID, providerGeneration: owner.providerGeneration,
                    fencingToken: observed.fencingToken),
                  try confirmStopped(observed.fencingToken) else { throw ClusterWorkerResetError.cleanupIncomplete }
            return false
            #else
            throw ClusterWorkerResetError.cleanupIncomplete
            #endif
        }
        switch container.lifecycle {
        case .running: return true
        case .missing, .created, .stopped, .exited: return false
        case .unknown, .failed: throw ClusterWorkerResetError.cleanupIncomplete
        }
    }
}
