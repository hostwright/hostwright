import Foundation
import HostwrightRuntime

public struct DesktopClusterNode: Decodable, Equatable, Identifiable, Sendable {
    public let nodeUUID: UUID
    public let name: String
    public let role: String
    public let condition: String
    public let cordoned: Bool
    public let capacityStatus: String
    public let lastHeartbeatAtMilliseconds: Int64?

    public var id: UUID { nodeUUID }
}

public struct DesktopClusterProjectPlacement: Equatable, Sendable {
    public let projectUUID: UUID
    public let projectName: String
    public let operationUUID: UUID
    public let replicas: [DesktopClusterReplica]
    public let nextReplicaOffset: Int?

    public func matches(project: String) -> Bool {
        if let id = UUID(uuidString: project) { return id == projectUUID }
        return project == projectName
    }
}

public struct DesktopClusterReplica: Decodable, Equatable, Identifiable, Sendable {
    public struct Observation: Decodable, Equatable, Sendable {
        public let resourceUUID: UUID
        public let observedAtMilliseconds: UInt64
        private let inventoryLifecycle: RuntimeInventoryLifecycleState
        private let inventoryHealth: RuntimeInventoryHealth

        public var lifecycle: String { inventoryLifecycle.rawValue }
        public var health: String { inventoryHealth.state?.rawValue ?? inventoryHealth.availability.rawValue }

        var isValid: Bool {
            observedAtMilliseconds > 0 && ((inventoryHealth.availability == .available) == (inventoryHealth.state != nil))
        }

        private enum CodingKeys: String, CodingKey {
            case inventoryLifecycle = "lifecycle"
            case inventoryHealth = "health"
            case resourceUUID
            case observedAtMilliseconds
        }
    }

    public let service: String
    public let index: Int
    public let nodeUUID: UUID
    public let placementID: UUID
    public let assignmentGeneration: Int64
    public let assignmentOutcome: String
    public let observationStatus: String
    public let observation: Observation?

    public var id: UUID { placementID }
    var coordinate: DesktopClusterServiceReplica { .init(name: service, index: index) }
}

public struct DesktopClusterDrainPlan: Equatable, Sendable {
    public struct Move: Decodable, Equatable, Sendable {
        public let serviceName: String
        public let replicaIndex: Int
        public let nodeUUID: UUID
        public let epoch: Int64

        var coordinate: DesktopClusterServiceReplica { .init(name: serviceName, index: replicaIndex) }
    }

    public let projectUUID: UUID
    public let operationUUID: UUID
    public let confirmationSHA256: String
    public let moves: [Move]
}

public struct DesktopClusterReview: Equatable, Identifiable, Sendable {
    public enum Action: String, Equatable, Sendable {
        case cordon, uncordon, drain
    }

    public let id: UUID
    public let nodeUUID: UUID
    public let action: Action
    public let drain: DesktopClusterDrainPlan?
    public let reviewOwner: UUID?

    init(nodeUUID: UUID, action: Action, drain: DesktopClusterDrainPlan? = nil, reviewOwner: UUID?) {
        id = UUID()
        self.nodeUUID = nodeUUID
        self.action = action
        self.drain = drain
        self.reviewOwner = reviewOwner
    }
}

struct DesktopClusterServiceReplica: Hashable {
    let name: String
    let index: Int

    var isValid: Bool { index >= 0 && name.wholeMatch(of: /[a-z0-9][a-z0-9-]{0,62}/) != nil }
}
