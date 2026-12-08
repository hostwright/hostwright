import Foundation
import HostwrightRuntime
import HostwrightState

extension ClusterAssignedReadinessCollection {
    package typealias ReplicaCommandRunner = @Sendable (ObservedRuntimeService, UUID, [String]) async throws -> RuntimeReplicaExecResult

    package func executeReplicaCommand(
        _ target: ClusterDependencyTarget, binding: ClusterAssignmentBinding, operationUUID: UUID, arguments: [String],
        authority: ClusterWorkerAssignmentAuthority, commandRunner: ReplicaCommandRunner? = nil,
        authorize: () throws -> Void
    ) async throws -> RuntimeReplicaExecResult {
        try AppleContainerInteractiveExecutor.validateReplicaExecArguments(arguments)
        let journal = ClusterWorkerAssignmentJournal(store: store)
        let result = try await journal.withCurrent(binding, operationUUID: operationUUID, authority: authority) { assignment in
            func requireCurrent() throws {
                try authorize()
                try journal.requireCurrent(assignment, authority: authority)
            }
            return try await withVerifiedReplica(target, assignment: assignment, observe: {
                try await sampleWorkerReplicas([target], assignment: assignment, journal: journal, authority: authority)
            }, requireCurrent: requireCurrent) { adapter, native, service in
                guard native.lifecycle == .running else { throw ClusterAssignmentStateError.staleAssignment }
                if let commandRunner {
                    guard let instance = UUID(uuidString: native.runtimeID) else { throw ClusterAssignmentStateError.staleAssignment }
                    try requireCurrent()
                    return try await commandRunner(service, instance, arguments)
                }
                let capability = try await adapter.capabilitySnapshot()
                return try await AppleContainerInteractiveExecutor().executeReplicaCommand(resourceIdentifier: service.resourceIdentifier,
                    arguments: arguments, capability: capability, authorize: requireCurrent)
            }
        }
        guard let result else {
            throw RuntimeInteractiveError.capabilityUnavailable(operation: .exec,
                reason: "This replica requires exact secret redaction for remote exec.")
        }
        return result
    }
}
