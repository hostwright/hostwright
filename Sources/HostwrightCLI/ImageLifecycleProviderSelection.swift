import HostwrightCore
import HostwrightRuntime

struct SelectedImageProvider: Sendable {
    let providerID: RuntimeProviderID
    let provider: any RuntimeImageLifecycleProviding
    let capability: RuntimeImageOperationCapabilityContract
}

extension ImageLifecycleCoordinator {
    func selectProvider(
        operation: RuntimeImageLifecycleOperation,
        selection: RuntimeProviderSelection
    ) async throws -> SelectedImageProvider {
        let candidates = selection.explicitProviderID.map { [$0] } ?? [
            RuntimeProviderID.appleContainerCLI,
            .appleContainerization
        ]
        var explicitUnavailableReason: RuntimeImageOperationCapabilityReason?
        for providerID in candidates {
            do {
                let adapter = try environment.runtimeAdapterForProvider(providerID)
                guard let provider = adapter as? any RuntimeImageLifecycleProviding else {
                    continue
                }
                let capability = try await provider.imageOperationCapabilities()
                guard capability.providerID == providerID else {
                    continue
                }
                let status = capability.status(for: operation)
                guard status.state == .available,
                      status.reason == .implemented else {
                    explicitUnavailableReason = status.reason
                    continue
                }
                return SelectedImageProvider(
                    providerID: providerID,
                    provider: provider,
                    capability: capability
                )
            } catch {
                continue
            }
        }
        let detail = explicitUnavailableReason.map {
            " (\($0.rawValue))"
        } ?? ""
        throw HostwrightDiagnostic(
            code: .imageUnavailable,
            message:
                "No selected runtime provider implements image " +
                "\(operation.rawValue)\(detail); no effects were attempted."
        )
    }
}
