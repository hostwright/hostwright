import HostwrightReconciler
import HostwrightRuntime

extension RuntimeProbeCapabilities {
    func forService(
        _ service: DesiredRuntimeService, in state: DesiredRuntimeState, adapter: any RuntimeAdapter, projectUUID: String
    ) -> Self {
        #if HOSTWRIGHT_TEST_RUNTIME
        if let providerID, let recording = adapter as? any RecordingReadinessProviding,
           recording.approvesReadiness(service, projectUUID: projectUUID),
           state.services.lazy.filter({ $0.logicalServiceName == service.logicalServiceName }).prefix(2).count == 1 {
            return .qualified(for: providerID, [.exec])
        }
        #endif
        return self
    }
}

#if HOSTWRIGHT_TEST_RUNTIME
/// The isolated worker can check one approved stand-in. This never grants process control.
package protocol RecordingReadinessProviding: RuntimeAdapter {
    func approvesReadiness(_ desired: DesiredRuntimeService, projectUUID: String) -> Bool
    func checkReadiness(
        _ request: RuntimeProbeExecutionRequest, desired: DesiredRuntimeService, owner: RuntimeInventoryOwnershipEvidence
    ) async -> RuntimeProbeAttemptResult
}

struct RecordingReadinessExecutor: RuntimeProbeExecuting {
    let runtime: any RecordingReadinessProviding
    let binding: LifecycleResourceBinding
    let desired: DesiredRuntimeService

    func executeProbe(_ request: RuntimeProbeExecutionRequest) async -> RuntimeProbeAttemptResult {
        await runtime.checkReadiness(request, desired: desired, owner: binding.ownershipEvidence)
    }
}
#endif
