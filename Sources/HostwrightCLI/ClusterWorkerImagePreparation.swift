import Foundation
import HostwrightCluster
import HostwrightRuntime
import HostwrightState

package enum ClusterWorkerImagePreparation {
    package static func pull(
        _ request: ClusterWorkerImagePullRequest, authority: ClusterWorkerAssignmentAuthority, store: SQLiteStateStore,
        environment: CLIEnvironment, requireLiveSession: @escaping @Sendable () throws -> Void
    ) async throws -> RuntimeImageDigestLock {
        let digest = try ClusterWorkerImagePullRequest.pinnedDigest(for: request.reference)
        let target = try RuntimeImageLifecycleContract.parsedPlatform(request.platform)
        guard request.nodeUUID == authority.nodeUUID,
              try hostwrightStateStoreConfiguration(explicitPath: nil, environment: environment).databasePath == store.path else {
            throw ClusterAssignmentStateError.invalidAuthority
        }
        let enclosing = RuntimeActivationAuthority.validator
        let requireCurrent: @Sendable () throws -> Void = {
            try Task.checkCancellation()
            try enclosing?()
            try requireLiveSession()
            try authority.requireCurrent(store: store)
        }
        return try await StateUpgradeService(store: store).withSerializedLifecycleMutation(lockWaitMilliseconds: 30_000) {
            try requireCurrent()
            let coordinator = ImageLifecycleCoordinator(environment: environment, stateStoreConfiguration: store.configuration)
            let selected: SelectedImageProvider
            let pullUnavailable: (any Error)?
            do {
                selected = try await coordinator.selectProvider(operation: .pull, selection: request.provider)
                pullUnavailable = nil
            } catch {
                try Task.checkCancellation()
                guard let inspector = try? await coordinator.selectProvider(operation: .inspect, selection: request.provider) else {
                    throw error
                }
                selected = inspector
                pullUnavailable = error
            }
            let before = try await selected.provider.capabilitySnapshot()
            guard before.descriptor.providerID == selected.providerID else { throw RuntimeImageDigestLockError.evidenceMismatch }
            let inventory = try await selected.provider.inventory()
            let cached = inventory.images.contains { image in
                image.references.contains(request.reference) && image.variants.contains {
                    $0.operatingSystem == target.operatingSystem && $0.architecture == target.architecture &&
                        (image.descriptorDigest == digest || $0.digest == digest)
                }
            }
            if !cached {
                if let pullUnavailable { throw pullUnavailable }
                try requireCurrent()
                _ = try await RuntimeActivationAuthority.$validator.withValue(requireCurrent) {
                    try await coordinator.executeAsyncForCache(
                        input: ImageLifecycleInput(
                            operation: .pull, sourceReferences: [request.reference], platform: request.platform,
                            expectedProviderID: selected.providerID, expectedCapabilitySHA256: selected.capability.capabilitySHA256
                        ),
                        selection: request.provider, allowPinnedVariantPull: true
                    )
                }
            }
            let evidence = try await selected.provider.localImageEvidence(for: request.reference)
            let after = try await selected.provider.capabilitySnapshot()
            guard after.canonicalSHA256 == before.canonicalSHA256 else { throw RuntimeImageDigestLockError.evidenceMismatch }
            let lock = try RuntimeImageDigestLock.resolve(
                requestedReference: request.reference, evidence: evidence, providerID: selected.providerID,
                capabilitySHA256: after.canonicalSHA256, nodeUUID: request.nodeUUID
            )
            try request.requireMatching(lock)
            try requireCurrent()
            try store.events.recordClusterImagePrepared(
                operation: request.requestUUID, worker: request.nodeUUID, recordedBy: authority.nodeUUID
            )
            return lock
        }
    }
}
