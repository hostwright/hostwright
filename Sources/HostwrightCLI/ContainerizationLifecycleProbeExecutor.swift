import Foundation
import HostwrightReconciler
import HostwrightRuntime

struct ContainerizationLifecycleProbeExecutor: RuntimeProbeExecuting, Sendable {
    let adapter: AppleContainerizationRuntimeAdapter
    let capability: RuntimeCapabilitySnapshot
    let target: ContainerizationHelperInstancePayload
    let desired: DesiredRuntimeService
    let nowMilliseconds: @Sendable () -> Int64

    static func bind(
        adapter: AppleContainerizationRuntimeAdapter, capability: RuntimeCapabilitySnapshot, binding: LifecycleResourceBinding,
        desired: DesiredRuntimeService, nowMilliseconds: @escaping @Sendable () -> Int64
    ) async throws -> Self {
        let inventory = try await adapter.passiveInventory(expectedCapabilitySHA256: capability.canonicalSHA256)
        let container = try exactContainer(in: inventory, identifier: binding.resourceIdentifier, ownership: binding.ownershipEvidence)
        guard let instance = UUID(uuidString: container.runtimeID), instance != UUID(uuidString: binding.resourceUUID) else {
            throw LifecycleSpecialExecutionError.invalidExactBinding
        }
        return Self(adapter: adapter, capability: capability, target: .init(resourceIdentifier: binding.resourceIdentifier,
            runtimeInstanceUUID: instance, expectedOwnership: binding.ownershipEvidence), desired: desired, nowMilliseconds: nowMilliseconds)
    }

    func requireCurrent() async throws {
        let inventory = try await adapter.passiveInventory(expectedCapabilitySHA256: capability.canonicalSHA256)
        let container = try Self.exactContainer(in: inventory, identifier: target.resourceIdentifier, ownership: target.expectedOwnership)
        guard UUID(uuidString: container.runtimeID) == target.runtimeInstanceUUID else {
            throw LifecycleSpecialExecutionError.invalidExactBinding
        }
    }

    func executeProbe(_ request: RuntimeProbeExecutionRequest) async -> RuntimeProbeAttemptResult {
        func result(_ outcome: RuntimeProbeAttemptOutcome, _ diagnostic: String = "") -> RuntimeProbeAttemptResult {
            .init(outcome: outcome, completedAtMilliseconds: nowMilliseconds(), diagnosticRedacted: diagnostic)
        }
        guard let configured = desired.probes[request.kind], configured.action == request.action,
              configured.timeoutSeconds == request.timeoutSeconds, request.resourceIdentifier == target.resourceIdentifier,
              request.attempt > 0, case .exec(let action) = request.action else {
            return result(.unavailable, "The native probe does not match the configured workload.")
        }
        do {
            try Task.checkCancellation()
            let code = try await adapter.probeExec(.init(target: target, arguments: action.command, timeoutSeconds: request.timeoutSeconds),
                                                   expectedCapabilitySHA256: capability.canonicalSHA256)
            try Task.checkCancellation()
            return code == 0 ? result(.succeeded) : result(.failed, "The native exec probe exited unsuccessfully.")
        } catch is CancellationError {
            return result(.cancelled, "The native probe was cancelled.")
        } catch {
            return result(.unavailable, "The native probe could not verify the owned instance.")
        }
    }

    private static func exactContainer(
        in inventory: RuntimeInventory, identifier: String, ownership: RuntimeInventoryOwnershipEvidence
    ) throws -> RuntimeInventoryContainer {
        let matches = inventory.containers.filter { $0.name == identifier || $0.ownership?.resourceUUID == ownership.resourceUUID }
        guard inventory.authority == .appleContainerizationRuntimeList, matches.count == 1, let container = matches.first,
              container.name == identifier, container.ownership == ownership, container.lifecycle == .running else {
            throw LifecycleSpecialExecutionError.invalidExactBinding
        }
        return container
    }
}
