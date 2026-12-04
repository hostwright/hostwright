import Foundation
import HostwrightState

public struct ClusterLifecycleDependencyGate: Codable, Equatable, Hashable, Sendable {
    public enum Condition: String, Codable, Hashable, Sendable {
        case started, ready, completed, stopped, removed
        case restartedStarted = "restarted-started"
        case restartedReady = "restarted-ready"
        case restartedCompleted = "restarted-completed"

        package func matches(_ fact: ClusterDependencyFact) -> Bool {
            let state = fact.state
            return switch self {
            case .started: state.satisfies(.started)
            case .ready: state.satisfies(.ready)
            case .completed: state.satisfies(.completed)
            case .stopped: state == .stopped || state == .completed || state == .removed
            case .removed: state == .removed
            case .restartedStarted: fact.restartVerified == true && state.satisfies(.started)
            case .restartedReady: fact.restartVerified == true && state.satisfies(.ready)
            case .restartedCompleted: fact.restartVerified == true && state.satisfies(.completed)
            }
        }
    }

    public let waitingPlacementID: UUID
    public let required: ClusterDependencyTarget
    public let condition: Condition

    init(waitingPlacementID: UUID, required: ClusterDependencyTarget, condition: Condition) {
        self.waitingPlacementID = waitingPlacementID
        self.required = required
        self.condition = condition
    }

    package func matches(_ fact: ClusterDependencyFact, operationUUID: UUID) throws -> Bool {
        try fact.requireValid()
        return fact.clusterOperationUUID == operationUUID && fact.target == required && condition.matches(fact)
    }

    var orderingKey: [String] {
        [waitingPlacementID.uuidString, required.nodeUUID.uuidString, required.placementID.uuidString,
         String(required.placementEpoch), String(required.assignmentGeneration), condition.rawValue]
    }
}
