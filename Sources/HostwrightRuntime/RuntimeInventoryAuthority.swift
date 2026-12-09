/// Provenance for a normalized container inventory. Only a completed runtime
/// list operation can provide authoritative production inventory.
public enum RuntimeInventoryAuthority: String, Codable, Equatable, Hashable, Sendable {
    case incomplete
    case appleContainerCLIRuntimeList = "apple-container-cli-runtime-list"
    case appleContainerizationRuntimeList = "apple-containerization-runtime-list"
    #if HOSTWRIGHT_TEST_RUNTIME
    case testRecordingRuntimeLedger = "test-recording-runtime-ledger"
    #endif

    public var isAuthoritative: Bool {
        self == .appleContainerCLIRuntimeList || self == .appleContainerizationRuntimeList
    }

    package func allowsExactClusterStopInventory(provider: RuntimeProviderID, allowRecording: Bool) -> Bool {
        #if HOSTWRIGHT_TEST_RUNTIME
        if allowRecording && self == .testRecordingRuntimeLedger && provider == .appleContainerCLI { return true }
        #endif
        return self == .appleContainerizationRuntimeList && provider == .appleContainerization
    }

    package func allowsAppleContainerCLIObservation(allowRecording: Bool) -> Bool {
        #if HOSTWRIGHT_TEST_RUNTIME
        if allowRecording && self == .testRecordingRuntimeLedger { return true }
        #endif
        return self == .appleContainerCLIRuntimeList
    }
}
