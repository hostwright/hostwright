import Foundation

public struct SchedulerNodeAlternative:
    Codable,
    Equatable,
    Hashable,
    Sendable
{
    public let nodeID: UUID
    public let scoreComponents: SchedulerScoreComponents
    public let topologyDetails: [String]?

    public init(nodeID: UUID, scoreComponents: SchedulerScoreComponents, topologyDetails: [String]? = nil) {
        self.nodeID = nodeID
        self.scoreComponents = scoreComponents
        self.topologyDetails = topologyDetails
    }
}
