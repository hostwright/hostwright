public enum ClusterCertificateLifecycleError:
    Error,
    Equatable,
    CustomStringConvertible,
    Sendable
{
    case invalidConfiguration(String)
    case invalidState(String)
    case notBootstrapped
    case alreadyBootstrapped
    case transitionInProgress
    case concurrentMutation
    case collision
    case tampered
    case credentialNotYetValid
    case credentialExpired
    case keychainLocked
    case accessDenied
    case cancelled
    case keychainFailure(Int32)
    case partialEffect
    case persistenceFailure(String)

    public var description: String {
        switch self {
        case .invalidConfiguration(let reason):
            "Cluster certificate lifecycle configuration is invalid: \(reason)"
        case .invalidState(let reason):
            "Cluster certificate lifecycle state is invalid: \(reason)"
        case .notBootstrapped:
            "Cluster certificate lifecycle is not bootstrapped."
        case .alreadyBootstrapped:
            "Cluster certificate lifecycle is already bootstrapped."
        case .transitionInProgress:
            "Cluster certificate lifecycle already has a pending transition."
        case .concurrentMutation:
            "Cluster certificate lifecycle state changed concurrently."
        case .collision:
            "Cluster certificate lifecycle ownership scope collides with an existing Keychain item."
        case .tampered:
            "Cluster certificate lifecycle evidence is missing, altered, or not exactly owned."
        case .credentialNotYetValid:
            "Cluster certificate credential is not yet valid."
        case .credentialExpired:
            "Cluster certificate credential has expired."
        case .keychainLocked:
            "The cluster certificate Keychain is locked and interaction is disabled."
        case .accessDenied:
            "The cluster certificate Keychain denied access."
        case .cancelled:
            "The cluster certificate Keychain operation was cancelled."
        case .keychainFailure(let status):
            "The cluster certificate Keychain operation failed with status \(status)."
        case .partialEffect:
            "Cluster certificate compensation was incomplete; recovery is required."
        case .persistenceFailure(let reason):
            "Cluster certificate lifecycle persistence failed: \(reason)"
        }
    }
}
