import Foundation
import HostwrightRuntime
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
        lockWaitMilliseconds: Int = 30_000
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
            return try repository.stageRemoval(intent)
        }
    }

    package func resumePending(runtime: @escaping RuntimeResolver) async throws -> ClusterWorkerResetRepository.Reset? {
        guard let pending = try repository.status(), !pending.completed else { return nil }
        return try await StateUpgradeService(store: store).withSerializedLifecycleMutation(lockWaitMilliseconds: 30_000) {
            guard try repository.status() == pending else { return nil }
            return try await execute(pending, runtime: runtime)
        }
    }

    private func execute(
        _ reset: ClusterWorkerResetRepository.Reset, runtime: RuntimeResolver
    ) async throws -> ClusterWorkerResetRepository.Reset {
        let plan = try repository.pendingPlan(for: reset)
        let grouped = Dictionary(grouping: plan.targets, by: \.ownership.providerID)
        for provider in grouped.keys.sorted(by: { $0.rawValue < $1.rawValue }) {
            let adapter = try runtime(provider)
            let capabilities = try await adapter.capabilitySnapshot()
            guard capabilities.descriptor.providerID == provider else { throw ClusterWorkerResetError.cleanupIncomplete }
            for target in grouped[provider, default: []] {
                try Task.checkCancellation()
                guard try Self.isRunning(target, in: await adapter.inventory(), mode: runtimeMode) else { continue }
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
        while true {
            try Task.checkCancellation()
            let owners = try repository.credentialOwners(for: reset)
            if owners.isEmpty { break }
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
        try repository.finish(reset)
        guard let completed = try repository.status(), completed.id == reset.id, completed.completed else {
            throw ClusterWorkerResetError.cleanupIncomplete
        }
        return completed
    }

    static func isRunning(
        _ target: ClusterWorkerResetRepository.Target, in inventory: RuntimeInventory, mode: RuntimeMode = .production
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
        guard matches.count == 1, container.ownership == target.ownership,
              container.name == target.resourceIdentifier || container.runtimeID == target.resourceIdentifier else {
            throw ClusterWorkerResetError.cleanupIncomplete
        }
        switch container.lifecycle {
        case .running: return true
        case .missing, .created, .stopped, .exited: return false
        case .unknown, .failed: throw ClusterWorkerResetError.cleanupIncomplete
        }
    }
}
