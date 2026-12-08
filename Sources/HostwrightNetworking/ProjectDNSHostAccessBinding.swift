import Foundation

public struct ProjectClusterServiceTarget: Codable, Equatable, Hashable, Sendable {
    public let projectUUID: UUID
    public let assignmentUUID: UUID
    public let serviceName: String
    public let nodeUUIDs: [UUID]

    public init(projectUUID: UUID, assignmentUUID: UUID, serviceName: String, nodeUUIDs: Set<UUID>) {
        self.projectUUID = projectUUID
        self.assignmentUUID = assignmentUUID
        self.serviceName = serviceName
        self.nodeUUIDs = nodeUUIDs.sorted { $0.uuidString < $1.uuidString }
    }

    package var isCanonical: Bool {
        serviceName.wholeMatch(of: /[a-z0-9][a-z0-9-]{0,62}/) != nil && nodeUUIDs.count <= 256
            && zip(nodeUUIDs, nodeUUIDs.dropFirst()).allSatisfy { $0.uuidString < $1.uuidString }
    }

    fileprivate var canonicalFields: [String] {
        [projectUUID.uuidString, assignmentUUID.uuidString, serviceName] + nodeUUIDs.map(\.uuidString)
    }
}

public struct ProjectDNSHostAccessBinding: Codable, Equatable, Hashable, Sendable {
    package static let maximumBindings = 4_096

    public let hostname: String
    public let protocolName: HostwrightHostAccessProtocol
    public let addressClass: HostwrightHostAccessAddressClass?
    public let listenAddress: String
    public let clientCIDR: String
    public let targetAddress: String?
    public let port: Int
    public let clusterTarget: ProjectClusterServiceTarget?

    public init(
        hostname: String, protocolName: HostwrightHostAccessProtocol, addressClass: HostwrightHostAccessAddressClass?,
        listenAddress: String, clientCIDR: String, targetAddress: String?, port: Int
    ) {
        self.hostname = hostname
        self.protocolName = protocolName
        self.addressClass = addressClass
        self.listenAddress = listenAddress
        self.clientCIDR = clientCIDR
        self.targetAddress = targetAddress
        self.port = port
        clusterTarget = nil
    }

    public init(clusterTarget: ProjectClusterServiceTarget, listenAddress: String, clientCIDR: String, port: Int) {
        hostname = clusterTarget.serviceName
        protocolName = .tcp
        addressClass = nil
        self.listenAddress = listenAddress
        self.clientCIDR = clientCIDR
        targetAddress = nil
        self.port = port
        self.clusterTarget = clusterTarget
    }

    package func matchesClusterRoute(project: UUID) -> Bool {
        guard let clusterTarget else { return false }
        return clusterTarget.projectUUID == project && clusterTarget.isCanonical && !clusterTarget.nodeUUIDs.isEmpty
            && hostname == clusterTarget.serviceName && protocolName == .tcp && addressClass == nil && targetAddress == nil
    }

    public static func canonicalPrecedes(_ lhs: Self, _ rhs: Self) -> Bool {
        lhs.canonicalFields.lexicographicallyPrecedes(rhs.canonicalFields)
    }

    private var canonicalFields: [String] {
        [hostname, protocolName.rawValue, String(format: "%05d", port), addressClass?.rawValue ?? "",
         listenAddress, clientCIDR, targetAddress ?? ""] + (clusterTarget?.canonicalFields ?? [])
    }
}
