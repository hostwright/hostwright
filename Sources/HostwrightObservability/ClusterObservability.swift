import Foundation

public struct ClusterOperationContext: Codable, Equatable, Sendable {
    public let clusterOperationUUID: UUID

    public init(clusterOperationUUID: UUID = UUID()) {
        self.clusterOperationUUID = clusterOperationUUID
    }
}

public enum ClusterEventKind: String, CaseIterable, Sendable {
    case nodeJoined = "cluster.node.joined"
    case nodeRejoined = "cluster.node.rejoined"
    case nodeReauthorized = "cluster.node.reauthorized"
    case nodeMetadataChanged = "cluster.node.metadata-changed"
    case nodeConditionChanged = "cluster.node.condition-changed"
    case nodeCordoned = "cluster.node.cordoned"
    case nodeUncordoned = "cluster.node.uncordoned"
    case nodeRemoved = "cluster.node.removed"
    case nodeReset = "cluster.node.reset"
    case nodeCertificateRotated = "cluster.node.certificate-rotated"
    case linkConnected = "cluster.link.connected"
    case linkHeartbeat = "cluster.link.heartbeat"
    case linkDisconnected = "cluster.link.disconnected"
    case linkRestoreInventory = "cluster.link.restore-inventory"
    case eventRetentionGap = "cluster.link.event-retention-gap"
    case eventIntegrityMismatch = "cluster.link.event-integrity-mismatch"
    case assignmentPlanned = "cluster.assignment.planned"
    case assignmentAccepted = "cluster.assignment.accepted"
    case assignmentCompleted = "cluster.assignment.completed"
    case assignmentReplicaReplaced = "cluster.assignment.replica-replaced"
    case assignmentRefused = "cluster.assignment.refused"
    case placementDecided = "cluster.placement.decided"
    case secretDelivered = "cluster.secret.delivered"
    case secretRevoked = "cluster.secret.revoked"
    case secretPolicyAllowed = "cluster.secret-policy.allowed"
    case secretPolicyDenied = "cluster.secret-policy.denied"
    case imagePrepared = "cluster.image.prepared"
    case tunnelOpened = "cluster.tunnel.opened"
    case tunnelClosed = "cluster.tunnel.closed"
    case serviceStreamDenied = "cluster.service-stream.denied"
}

public enum ClusterNodeCondition: String, Codable, Sendable {
    case ready = "Ready"
    case notReady = "NotReady"
    case unknown = "Unknown"
    case versionSkew = "VersionSkew"
}

public enum ClusterAssignmentRefusalReason: String, Codable, Equatable, Sendable {
    case staleAssignment = "stale-assignment"
    case confirmedPlanChanged = "confirmed-plan-changed"
    case insufficientCapacity = "insufficient-capacity"
    case providerUnavailable = "provider-unavailable"
    case imageUnavailable = "image-unavailable"
    case policyDenied = "policy-denied"
    case ownershipConflict = "ownership-conflict"

    public var excludesNodeFromReplan: Bool {
        self == .insufficientCapacity || self == .providerUnavailable || self == .imageUnavailable
    }
}

public struct ClusterLinkMeasurement: Codable, Equatable, Sendable {
    public let roundTripMilliseconds: UInt64?
    public let bytesTransferred: UInt64?
    public let openStreams: UInt32?
    public let heartbeatAgeMilliseconds: UInt64?

    public init(
        roundTripMilliseconds: UInt64? = nil,
        bytesTransferred: UInt64? = nil,
        openStreams: UInt32? = nil,
        heartbeatAgeMilliseconds: UInt64? = nil
    ) {
        self.roundTripMilliseconds = roundTripMilliseconds
        self.bytesTransferred = bytesTransferred
        self.openStreams = openStreams
        self.heartbeatAgeMilliseconds = heartbeatAgeMilliseconds
    }
}

public enum ClusterMetric {
    public static let roundTrip = "hostwright_cluster_link_round_trip_seconds"
    public static let transferredBytes = "hostwright_cluster_link_transferred_bytes_total"
    public static let openStreams = "hostwright_cluster_link_open_streams"
    public static let heartbeatAge = "hostwright_cluster_heartbeat_age_seconds"
    public static let assignmentLatency = "hostwright_cluster_assignment_latency_seconds"

    static let descriptors = [
        HostwrightMetricDescriptor(name: roundTrip, type: .summary),
        HostwrightMetricDescriptor(name: transferredBytes, type: .counter),
        HostwrightMetricDescriptor(name: openStreams, type: .gauge),
        HostwrightMetricDescriptor(name: heartbeatAge, type: .summary),
        HostwrightMetricDescriptor(name: assignmentLatency, type: .summary)
    ]
}
