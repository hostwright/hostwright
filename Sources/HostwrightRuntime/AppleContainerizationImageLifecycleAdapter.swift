import Foundation

extension AppleContainerizationRuntimeAdapter: RuntimeImageLifecycleProviding {
    public func imageOperationCapabilities()
        async throws -> RuntimeImageOperationCapabilityContract
    {
        let snapshot = try await capabilitySnapshot()
        let supportsPull = snapshot.features.contains { $0.feature == .pinnedImagePull && $0.state == .available && $0.reason == .implemented }
        let operations = RuntimeImageLifecycleOperation.allCases.map { operation in
            let available = operation == .inspect || (operation == .pull && supportsPull)
            return RuntimeImageOperationCapability(
                operation: operation,
                state: available ? .available : .unavailable,
                reason: available ? .implemented : .providerUnsupported
            )
        }
        return try RuntimeImageOperationCapabilityContract(
            providerID: .appleContainerization,
            capabilitySHA256: snapshot.canonicalSHA256,
            operations: operations
        )
    }

    public func performImageOperation(
        _ request: RuntimeImageLifecycleRequest,
        confirmation: RuntimeMutationConfirmation?,
        progress: @escaping @Sendable (RuntimeImageProgressEvent) async -> Void
    ) async throws -> RuntimeImageOperationResult {
        let capability = try await imageOperationCapabilities()
        try capability.requireAvailable(request.operation)
        if request.operation == .pull {
            return try await performPinnedImagePull(request, confirmation: confirmation, capability: capability, progress: progress)
        }
        guard request.operation == .inspect,
              request.capabilitySHA256 == capability.capabilitySHA256,
              confirmation == nil else {
            throw RuntimeAdapterError.mutationUnavailableByPolicy(
                "The Containerization helper does not implement image mutation operations."
            )
        }
        let resolving = try RuntimeImageProgressEvent(
            operation: .inspect,
            operationID: request.operationID,
            idempotencyKey: request.idempotencyKey,
            sequence: 0,
            stage: .resolving,
            completedBytes: 0
        )
        await progress(resolving)
        let inventory = try await inventory()
        let requested = Set(request.sourceReferences)
        let selected = inventory.images.filter {
            !requested.isDisjoint(with: $0.references)
        }
        let observedReferences = Set(selected.flatMap(\.references))
        guard requested.isSubset(of: observedReferences) else {
            throw RuntimeImageLifecycleContractError.invalidResult
        }
        let records = try selected.map { image in
            try RuntimeImageRecord(
                digest: image.descriptorDigest,
                references: image.references,
                mediaType: "application/vnd.oci.image.index.v1+json",
                sizeBytes: 0,
                variants: try image.variants.map {
                    try RuntimeImageVariantRecord(
                        digest: $0.digest,
                        operatingSystem: $0.operatingSystem,
                        architecture: $0.architecture,
                        sizeBytes: 0
                    )
                }
            )
        }
        let complete = try RuntimeImageProgressEvent(
            operation: .inspect,
            operationID: request.operationID,
            idempotencyKey: request.idempotencyKey,
            sequence: 1,
            stage: .complete,
            completedBytes: 0
        )
        await progress(complete)
        return try RuntimeImageOperationResult(
            operation: .inspect,
            operationID: request.operationID,
            idempotencyKey: request.idempotencyKey,
            planSHA256: request.planSHA256(),
            providerID: .appleContainerization,
            providerVersion: try await runtimeVersion(),
            disposition: .unchanged,
            images: records
        )
    }

    private func performPinnedImagePull(
        _ request: RuntimeImageLifecycleRequest, confirmation: RuntimeMutationConfirmation?,
        capability: RuntimeImageOperationCapabilityContract,
        progress: @escaping @Sendable (RuntimeImageProgressEvent) async -> Void
    ) async throws -> RuntimeImageOperationResult {
        let plan = try request.planSHA256()
        guard confirmation?.confirmed == true, confirmation?.planHash == plan, confirmation?.context == nil else {
            throw RuntimeAdapterError.commandRejected(classification: .mutating, message: "Image pull requires the exact confirmed request plan.")
        }
        let pull = ContainerizationHelperPinnedImagePull(request: request, planSHA256: plan)
        let pin = try pull.requireConfirmed(capabilitySHA256: capability.capabilitySHA256, idempotencyKey: request.idempotencyKey)
        await progress(try RuntimeImageProgressEvent(operation: .pull, operationID: request.operationID,
            idempotencyKey: request.idempotencyKey, sequence: 0, stage: .resolving, completedBytes: 0))
        let pulled = try await pullPinnedImage(pull)
        let evidence = pulled.evidence
        guard evidence.reference == pin.reference, evidence.descriptorDigest == pin.digest,
              evidence.operatingSystem == "linux", evidence.architecture == "arm64" else {
            throw RuntimeImageDigestLockError.evidenceMismatch
        }
        let record = try RuntimeImageRecord(digest: evidence.descriptorDigest, references: [evidence.reference],
            mediaType: evidence.descriptorDigest == evidence.variantDigest
                ? "application/vnd.oci.image.manifest.v1+json" : "application/vnd.oci.image.index.v1+json",
            sizeBytes: 0, variants: [.init(digest: evidence.variantDigest, operatingSystem: evidence.operatingSystem,
                                        architecture: evidence.architecture, sizeBytes: 0)])
        await progress(try RuntimeImageProgressEvent(operation: .pull, operationID: request.operationID,
            idempotencyKey: request.idempotencyKey, sequence: 1, stage: .complete, completedBytes: 0))
        return try RuntimeImageOperationResult(operation: .pull, operationID: request.operationID,
            idempotencyKey: request.idempotencyKey, planSHA256: plan, providerID: .appleContainerization,
            providerVersion: try await runtimeVersion(), disposition: pulled.inserted ? .succeeded : .unchanged, images: [record])
    }
}
