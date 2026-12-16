#if HOSTWRIGHT_TEST_RUNTIME
import Foundation
import HostwrightDaemonCore
import HostwrightRuntime

extension HostwrightTestRecordingRuntime {
    private struct RecordingInspection: Encodable {
        let schemaVersion = 1
        let providerID = HostwrightTestRecordingRuntime.providerID.rawValue
        let capabilitySHA256: String
        let inventorySHA256: String
        let container: RuntimeInventoryContainer
    }

    func inspectRecording(_ placement: UUID) async throws -> DaemonProcessResult {
        let observed = try await inventory()
        let matches = observed.containers.filter { $0.ownership?.resourceUUID == placement.uuidString.lowercased() }
        guard observed.authority == .testRecordingRuntimeLedger, matches.count == 1,
              let container = matches.first, container.lifecycle == .running,
              container.ownership?.providerID == Self.lifecycleBinding, container.imageID != nil else {
            throw DaemonError.invalidConfiguration("Expected one running digest-pinned recorded placement.")
        }
        let result = RecordingInspection(
            capabilitySHA256: try await capabilitySnapshot().canonicalSHA256,
            inventorySHA256: observed.semanticSHA256,
            container: container
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return DaemonProcessResult(standardOutput: String(decoding: try encoder.encode(result), as: UTF8.self) + "\n")
    }
}
#endif
