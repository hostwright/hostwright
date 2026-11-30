import Foundation

public enum ClusterNodeSessionOperation: Sendable {
    case heartbeat, status, events
    case assignment, secret, serviceStream
}

public enum ClusterNodeSessionMode: Equatable, Sendable {
    case operational, observationOnly

    public init(localRelease: String, peerRelease: String) throws {
        guard [localRelease, peerRelease].allSatisfy({ value in
            value.utf8.count <= 128 && value.wholeMatch(
                of: /[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9.-]+)?(\+[A-Za-z0-9.-]+)?/
            ) != nil
        }) else { throw ClusterNodeSessionError.invalidRelease }
        self = localRelease == peerRelease ? .operational : .observationOnly
    }

    public func require(_ operation: ClusterNodeSessionOperation) throws {
        guard self == .observationOnly else { return }
        switch operation {
        case .heartbeat, .status, .events: return
        case .assignment, .secret, .serviceStream: throw ClusterNodeSessionError.versionSkew
        }
    }
}

public enum ClusterNodeSessionError: Error, Equatable, Sendable, StateTransactionPreservedError {
    case invalidRelease, invalidWorker, versionSkew
}
