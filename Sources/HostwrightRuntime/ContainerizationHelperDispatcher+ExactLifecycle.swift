import Foundation

extension ContainerizationHelperDispatcher {
    func exactLifecycle(
        payload: Data, operation: ContainerizationHelperOperation, nowUnixMilliseconds: Int64
    ) async throws -> Data {
        switch operation {
        case .observeAfterRunCreateDeadline:
            return try await execute(
                payload: payload, operation: operation, nowUnixMilliseconds: nowUnixMilliseconds,
                payloadType: ContainerizationHelperRunCreateObservation.self,
                validate: { request in
                    guard request.mutationContext == nil else { throw ContainerizationHelperServiceError.invalidPayload }
                    try Self.requireText(request.payload.resourceIdentifier)
                    guard request.payload.dispatchDeadlineMilliseconds > 0,
                          request.payload.dispatchDeadlineMilliseconds <= nowUnixMilliseconds else {
                        throw ContainerizationHelperServiceError.invalidPayload
                    }
                },
                action: { [backend] request in try await backend.observeAfterRunCreateDeadline(request.payload) }
            )
        case .startToExit:
            return try await execute(
                payload: payload, operation: operation, nowUnixMilliseconds: nowUnixMilliseconds,
                payloadType: ContainerizationHelperRunPayload.self,
                validate: { request in
                    let instance = request.payload.instance
                    let context = try Self.requireMutation(request, resourceUUID: instance.expectedOwnership.resourceUUID)
                    try Self.requireText(instance.resourceIdentifier)
                    try request.payload.requireMatching(context)
                    guard request.deadlineUnixMilliseconds - nowUnixMilliseconds >= request.payload.timeoutSeconds * 1_000 else {
                        throw ContainerizationHelperServiceError.invalidPayload
                    }
                },
                action: { [backend] request in
                    let context = try Self.requireMutation(request, resourceUUID: request.payload.instance.expectedOwnership.resourceUUID)
                    let result = try await backend.startToExit(request.payload, context: context)
                    guard request.payload.matchesExit(result, context: context) else {
                        throw ContainerizationHelperServiceError.invalidPayload
                    }
                    return result
                }
            )
        case .stopExact, .startExact, .deleteExact:
            return try await execute(
                payload: payload, operation: operation, nowUnixMilliseconds: nowUnixMilliseconds,
                payloadType: ContainerizationHelperInstancePayload.self,
                validate: { request in
                    let context = try Self.requireMutation(request, resourceUUID: request.payload.expectedOwnership.resourceUUID)
                    try Self.requireText(request.payload.resourceIdentifier)
                    try request.payload.requireMatching(context)
                },
                action: { [backend] request in
                    let context = try Self.requireMutation(request, resourceUUID: request.payload.expectedOwnership.resourceUUID)
                    let result: ContainerizationHelperMutationResult
                    let lifecycle: RuntimeInventoryLifecycleState
                    switch operation {
                    case .startExact:
                        result = try await backend.startExact(request.payload, context: context)
                        lifecycle = .running
                    case .stopExact:
                        result = try await backend.stopExact(request.payload, context: context)
                        lifecycle = .stopped
                    case .deleteExact:
                        result = try await backend.deleteExact(request.payload, context: context)
                        lifecycle = .missing
                    default:
                        throw ContainerizationHelperServiceError.invalidPayload
                    }
                    return try Self.requireVerifiedResult(result, resourceIdentifier: request.payload.resourceIdentifier, lifecycle: lifecycle)
                }
            )
        default:
            throw ContainerizationHelperServiceError.operationMismatch
        }
    }
}

public extension ContainerizationHelperBackend {
    func observeAfterRunCreateDeadline(_ request: ContainerizationHelperRunCreateObservation) async throws -> ContainerizationHelperObservation {
        throw ContainerizationHelperBackendError.unavailable("Expired Run create observation is unavailable.")
    }

    func deleteExact(
        _ request: ContainerizationHelperInstancePayload, context: RuntimeMutationContext
    ) async throws -> ContainerizationHelperMutationResult {
        throw ContainerizationHelperBackendError.unavailable("Exact native retirement is unavailable.")
    }

    func startExact(
        _ request: ContainerizationHelperInstancePayload, context: RuntimeMutationContext
    ) async throws -> ContainerizationHelperMutationResult {
        throw ContainerizationHelperBackendError.unavailable("Exact native start is unavailable.")
    }

    func startToExit(
        _ request: ContainerizationHelperRunPayload, context: RuntimeMutationContext
    ) async throws -> RuntimeExitedInstance {
        throw ContainerizationHelperBackendError.unavailable("Exact native run completion is unavailable.")
    }
}
