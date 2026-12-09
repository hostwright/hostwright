import Foundation

extension ContainerizationHelperClient {
    package func observe(expectedCapabilitySHA256: String?) async throws -> RuntimeInventory {
        let snapshot = try await requireSnapshot()
        let capability = snapshot.canonicalSHA256
        guard expectedCapabilitySHA256 == nil || expectedCapabilitySHA256 == capability else {
            throw ContainerizationHelperClientError.invalidResponse
        }
        let result: ContainerizationHelperObservation = try await request(
            operation: .observe,
            capabilityDigest: capability,
            mutationContext: nil,
            idempotencyKey: "observe/\(UUID().uuidString.lowercased())",
            payload: ContainerizationHelperObservePayload(includeResourceUsage: true)
        )
        return try inventory(result)
    }

    package func observePassive(expectedCapabilitySHA256: String) async throws -> RuntimeInventory {
        let current = try await requireSnapshot()
        guard current.canonicalSHA256 == expectedCapabilitySHA256 else { throw ContainerizationHelperClientError.invalidResponse }
        let result: ContainerizationHelperObservation = try await request(
            operation: .observePassive, capabilityDigest: current.canonicalSHA256, mutationContext: nil,
            idempotencyKey: "observe-passive/\(UUID().uuidString.lowercased())", payload: ContainerizationHelperEmptyPayload()
        )
        return try inventory(result)
    }

    package func observeAfterRunCreateDeadline(
        _ payload: ContainerizationHelperRunCreateObservation, expectedCapabilitySHA256: String
    ) async throws -> RuntimeInventory {
        let snapshot = try await requireSnapshot()
        guard snapshot.canonicalSHA256 == expectedCapabilitySHA256 else { throw ContainerizationHelperClientError.invalidResponse }
        let result: ContainerizationHelperObservation = try await request(
            operation: .observeAfterRunCreateDeadline, capabilityDigest: snapshot.canonicalSHA256, mutationContext: nil,
            idempotencyKey: "observe-run-create/\(UUID().uuidString.lowercased())", payload: payload
        )
        return try inventory(result)
    }

    func inventory(_ result: ContainerizationHelperObservation) throws -> RuntimeInventory {
        do {
            let inventory = try result.validatedInventory()
            return try RuntimeInventoryBuilder.markRuntimeListAuthoritative(
                inventory,
                source: .appleContainerizationRuntimeList
            )
        }
        catch { throw ContainerizationHelperClientError.invalidResponse }
    }

    func mutateExactInstance(
        _ operation: ContainerizationHelperOperation, payload: ContainerizationHelperInstancePayload, context: RuntimeMutationContext,
        expectedLifecycle: RuntimeInventoryLifecycleState
    ) async throws -> ContainerizationHelperMutationResult {
        try payload.requireMatching(context)
        let result = try await mutation(operation, payload: payload, context: context)
        guard result.resourceIdentifier == payload.resourceIdentifier, result.lifecycle == expectedLifecycle else {
            throw ContainerizationHelperClientError.responseMismatch
        }
        return result
    }

    func startToExit(
        _ payload: ContainerizationHelperRunPayload, context: RuntimeMutationContext
    ) async throws -> RuntimeExitedInstance {
        try payload.requireMatching(context)
        let current = try await requireSnapshot()
        guard current.canonicalSHA256 == context.capabilitySHA256 else {
            throw staleCapabilityFailure(context)
        }
        let result: RuntimeExitedInstance = try await request(
            operation: .startToExit, capabilityDigest: current.canonicalSHA256, mutationContext: context,
            idempotencyKey: context.operationID, payload: payload,
            minimumTimeoutMilliseconds: (payload.timeoutSeconds + 10) * 1_000
        )
        guard payload.matchesExit(result, context: context) else {
            throw ContainerizationHelperClientError.responseMismatch
        }
        return result
    }
}
