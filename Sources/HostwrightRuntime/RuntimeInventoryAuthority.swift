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
}
