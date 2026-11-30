import Foundation
import HostwrightRuntime

public struct ClusterDependencyTarget: Codable, Equatable, Hashable, Sendable {
    public let projectUUID: UUID
    public let nodeUUID: UUID
    public let placementID: UUID
    public let placementEpoch: Int64
    public let assignmentGeneration: Int64

    public init(projectUUID: UUID, nodeUUID: UUID, placementID: UUID, placementEpoch: Int64, assignmentGeneration: Int64) throws {
        guard placementEpoch > 0, assignmentGeneration > 0 else { throw ClusterDependencyFactError.invalidFact }
        self.projectUUID = projectUUID
        self.nodeUUID = nodeUUID
        self.placementID = placementID
        self.placementEpoch = placementEpoch
        self.assignmentGeneration = assignmentGeneration
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            projectUUID: fields.decode(UUID.self, forKey: .projectUUID), nodeUUID: fields.decode(UUID.self, forKey: .nodeUUID),
            placementID: fields.decode(UUID.self, forKey: .placementID), placementEpoch: fields.decode(Int64.self, forKey: .placementEpoch),
            assignmentGeneration: fields.decode(Int64.self, forKey: .assignmentGeneration)
        )
    }
}

public enum ClusterDependencyState: String, Codable, Equatable, Sendable {
    case unavailable, started, ready, completed, stopped, removed

    fileprivate var canVerifyRestart: Bool { [.started, .ready, .completed].contains(self) }

    public func satisfies(_ condition: RuntimeDependencyCondition) -> Bool {
        switch condition {
        case .started: self == .started || self == .ready
        case .ready: self == .ready
        case .completed: self == .completed
        }
    }
}

public struct ClusterDependencyFact: Codable, Equatable, Sendable {
    public let clusterOperationUUID: UUID
    public let target: ClusterDependencyTarget
    public let sequence: Int64
    public let state: ClusterDependencyState
    public let observedAtMilliseconds: Int64
    public let resourceUUID: UUID?
    public let restartVerified: Bool?

    package init(
        clusterOperationUUID: UUID, target: ClusterDependencyTarget, sequence: Int64, state: ClusterDependencyState,
        observedAtMilliseconds: Int64, resourceUUID: UUID?, restartVerified: Bool?
    ) {
        self.clusterOperationUUID = clusterOperationUUID
        self.target = target
        self.sequence = sequence
        self.state = state
        self.observedAtMilliseconds = observedAtMilliseconds
        self.resourceUUID = resourceUUID
        self.restartVerified = restartVerified
    }

    package func requireValid() throws {
        guard sequence > 0, observedAtMilliseconds >= 0, target.placementEpoch > 0, target.assignmentGeneration > 0,
              state == .unavailable || resourceUUID != nil,
              restartVerified != true || state.canVerifyRestart else {
            throw ClusterDependencyFactError.invalidFact
        }
    }
}

public enum ClusterDependencyFactError: Error, Equatable, Sendable, StateTransactionPreservedError {
    case invalidFact, unauthorizedSource, staleObservation, conflictingReplay, sequenceExhausted
}
