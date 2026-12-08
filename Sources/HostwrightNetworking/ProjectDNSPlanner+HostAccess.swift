import Foundation

extension ProjectDNSPlanner {
    static func canonicalHostAccessBindings(
        _ values: [ProjectDNSHostAccessBinding], projectUUID: String
    ) throws -> [ProjectDNSHostAccessBinding] {
        guard values.count <= maximumRecords else {
            throw ProjectDNSPlanningError.limitExceeded(
                kind: "host-access binding count",
                limit: maximumRecords
            )
        }
        var identities = Set<ProjectDNSHostAccessBinding>()
        var hostnameOwners: [String: ProjectDNSHostAccessBinding] = [:]
        var socketOwners: [String: ProjectDNSHostAccessBinding] = [:]
        for value in values {
            guard canonicalIPv4(value.listenAddress) == value.listenAddress,
                  canonicalIPv4CIDR(value.clientCIDR) == value.clientCIDR, (1...65_535).contains(value.port) else {
                throw ProjectDNSPlanningError.invalidHostAccess(
                    "hostname, IPv4 address, or port is invalid"
                )
            }
            if value.clusterTarget != nil {
                guard let project = UUID(uuidString: projectUUID), value.matchesClusterRoute(project: project) else {
                    throw ProjectDNSPlanningError.invalidHostAccess("cluster target does not match the project and TCP listener")
                }
            } else {
                guard HostwrightHostAccessPolicy.isValidHostname(value.hostname), value.addressClass != nil,
                      let target = value.targetAddress, canonicalIPv4(target) == target else {
                    throw ProjectDNSPlanningError.invalidHostAccess("hostname, IPv4 address, or port is invalid")
                }
            }
            guard identities.insert(value).inserted else {
                throw ProjectDNSPlanningError.invalidHostAccess(
                    "duplicate endpoint '\(value.hostname)'"
                )
            }
            if value.clusterTarget == nil, let prior = hostnameOwners[value.hostname],
               (
                   prior.listenAddress != value.listenAddress ||
                       prior.clientCIDR != value.clientCIDR
               ) {
                throw ProjectDNSPlanningError.invalidHostAccess(
                    "hostname '\(value.hostname)' has conflicting broker addresses"
                )
            }
            if value.clusterTarget == nil { hostnameOwners[value.hostname] = value }
            let socket = [
                value.listenAddress,
                String(value.port),
                value.protocolName.rawValue
            ].joined(separator: "\u{1f}")
            if let prior = socketOwners[socket],
               prior.targetAddress != value.targetAddress ||
                prior.clientCIDR != value.clientCIDR ||
                prior.addressClass != value.addressClass || prior.clusterTarget != value.clusterTarget {
                throw ProjectDNSPlanningError.invalidHostAccess(
                    "listener \(value.listenAddress):\(value.port)/\(value.protocolName.rawValue) has conflicting targets"
                )
            }
            socketOwners[socket] = value
        }
        return values.sorted(
            by: ProjectDNSHostAccessBinding.canonicalPrecedes
        )
    }

    private static func canonicalIPv4CIDR(
        _ value: String
    ) -> String? {
        let components = value.split(
            separator: "/",
            omittingEmptySubsequences: false
        )
        guard components.count == 2,
              let address = canonicalIPv4(String(components[0])),
              let prefix = Int(components[1]),
              (0...32).contains(prefix) else {
            return nil
        }
        var raw = in_addr()
        guard address.withCString({
            inet_pton(AF_INET, $0, &raw)
        }) == 1 else {
            return nil
        }
        let hostOrder = UInt32(bigEndian: raw.s_addr)
        let mask = prefix == 0
            ? UInt32(0)
            : UInt32.max << UInt32(32 - prefix)
        guard hostOrder & mask == hostOrder else { return nil }
        return "\(address)/\(prefix)"
    }
}
