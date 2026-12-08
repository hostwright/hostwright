import Foundation
import HostwrightRuntime

extension ContainerizationFrameworkBackend {
    func observeAfterRunCreateDeadline(_ request: ContainerizationHelperRunCreateObservation) async throws -> ContainerizationHelperObservation {
        guard request.dispatchDeadlineMilliseconds > 0, request.dispatchDeadlineMilliseconds <= runClockMilliseconds(),
              !inFlightMutations.contains(request.resourceIdentifier) else {
            throw ContainerizationHelperBackendError.conflict("Run create may still publish a native record.")
        }
        try store.recordRunCreateDeadline(request.dispatchDeadlineMilliseconds)
        return try await observePassive()
    }

    func delete(
        _ request: ContainerizationHelperMutationPayload,
        context: RuntimeMutationContext
    ) async throws -> ContainerizationHelperMutationResult {
        try await deleteRecord(requireRecord(request, context: context))
    }

    func startExact(
        _ request: ContainerizationHelperInstancePayload, context: RuntimeMutationContext
    ) async throws -> ContainerizationHelperMutationResult {
        let current = try requireExactInstance(request, context: context)
        guard current.mutationContext == context else { throw ContainerizationHelperBackendError.conflict("The candidate belongs to another operation.") }
        if current.phase == .running {
            return result(for: current.resourceIdentifier, lifecycle: .running)
        }
        guard current.hasStartedInstance == false else {
            throw ContainerizationHelperBackendError.conflict("The approved candidate already used its first start.")
        }
        return try await startRecord(current, context: context)
    }

    func startToExit(
        _ request: ContainerizationHelperRunPayload, context: RuntimeMutationContext
    ) async throws -> RuntimeExitedInstance {
        try request.requireMatching(context)
        let current = try requireExactInstance(request.instance, context: context)
        guard current.mutationContext == context else {
            throw ContainerizationHelperBackendError.conflict("The one-off instance belongs to another operation.")
        }
        if current.hasStartedInstance == false {
            _ = try await startRecord(current, context: context, runTimeoutSeconds: request.timeoutSeconds)
        }
        guard let record = records[current.resourceIdentifier], record.mutationContext == context,
              record.phase == .stopped, record.runTimeoutSeconds == request.timeoutSeconds,
              let instanceID = record.runtimeInstanceID,
              UUID(uuidString: instanceID) == request.instance.runtimeInstanceUUID,
              let exit = record.initExit, exit.operationID == context.operationID else {
            throw ContainerizationHelperBackendError.conflict("The exact one-off exit could not be verified.")
        }
        return RuntimeExitedInstance(runtimeInstanceID: instanceID, initExit: exit)
    }

    func stopExact(
        _ request: ContainerizationHelperInstancePayload, context: RuntimeMutationContext
    ) async throws -> ContainerizationHelperMutationResult {
        let current = try requireExactInstance(request, context: context)
        if current.phase == .stopped {
            return result(for: current.resourceIdentifier, lifecycle: .stopped)
        }
        return try await stopRecord(current, tracked: true)
    }

    func deleteExact(
        _ request: ContainerizationHelperInstancePayload, context: RuntimeMutationContext
    ) async throws -> ContainerizationHelperMutationResult {
        let current = try requireExactInstance(request, context: context, resumingDelete: true)
        guard current.isExactlyDeletable else {
            throw ContainerizationHelperBackendError.conflict("The approved instance must be stopped before retirement.")
        }
        return try await deleteRecord(current)
    }

    private func requireExactInstance(
        _ request: ContainerizationHelperInstancePayload, context: RuntimeMutationContext, resumingDelete: Bool = false
    ) throws -> ContainerizationHelperPersistedRecord {
        try request.requireMatching(context)
        guard let stored = records[request.resourceIdentifier],
              stored.mutationContext.capabilitySHA256 == context.capabilitySHA256,
              stored.mutationContext.fencingToken == context.fencingToken,
              stored.runtimeInstanceID.flatMap(UUID.init(uuidString:)) == request.runtimeInstanceUUID else {
            throw ContainerizationHelperBackendError.conflict("The approved native instance changed before mutation.")
        }
        let proof = ContainerizationHelperMutationPayload(resourceIdentifier: request.resourceIdentifier,
            resourceUUID: request.expectedOwnership.resourceUUID, expectedOwnership: request.expectedOwnership)
        return try requireRecord(proof, context: stored.mutationContext, resumingDelete: resumingDelete)
    }
}

extension ContainerizationHelperPersistedRecord {
    var isExactlyDeletable: Bool {
        [.stopped, .preparedDelete].contains(phase) || (hasStartedInstance == false && [.created, .failed].contains(phase))
    }
}
