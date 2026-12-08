import Darwin
import Foundation

public enum ProjectDNSRecordType: String, Codable, CaseIterable, Sendable {
    case a = "A"
    case aaaa = "AAAA"

    fileprivate var sortOrder: Int {
        switch self {
        case .a: return 0
        case .aaaa: return 1
        }
    }
}

public struct ProjectDNSRecord: Codable, Equatable, Hashable, Sendable {
    public let name: String
    public let type: ProjectDNSRecordType
    public let address: String
    public let ttlSeconds: Int

    public init(
        name: String,
        type: ProjectDNSRecordType,
        address: String,
        ttlSeconds: Int
    ) {
        self.name = name
        self.type = type
        self.address = address
        self.ttlSeconds = ttlSeconds
    }
}

public struct ProjectDNSReplica: Codable, Equatable, Sendable {
    public let name: String
    public let isReady: Bool
    public let ipv4Addresses: [String]
    public let ipv6Addresses: [String]

    public init(
        name: String,
        isReady: Bool,
        ipv4Addresses: [String] = [],
        ipv6Addresses: [String] = []
    ) {
        self.name = name
        self.isReady = isReady
        self.ipv4Addresses = ipv4Addresses
        self.ipv6Addresses = ipv6Addresses
    }
}

public struct ProjectDNSService: Codable, Equatable, Sendable {
    public let name: String
    public let aliases: [String]
    public let replicas: [ProjectDNSReplica]

    public init(
        name: String,
        aliases: [String] = [],
        replicas: [ProjectDNSReplica]
    ) {
        self.name = name
        self.aliases = aliases
        self.replicas = replicas
    }
}

public struct ProjectIngressBackend:
    Codable,
    Equatable,
    Hashable,
    Sendable
{
    public let serviceUUID: String
    public let address: String
    public let port: Int

    public init(
        serviceUUID: String,
        address: String,
        port: Int
    ) {
        self.serviceUUID = serviceUUID
        self.address = address
        self.port = port
    }

    public static func canonicalPrecedes(
        _ lhs: Self,
        _ rhs: Self
    ) -> Bool {
        (lhs.serviceUUID, lhs.address, lhs.port) <
            (rhs.serviceUUID, rhs.address, rhs.port)
    }
}

public struct ProjectIngressRouteBinding:
    Codable,
    Equatable,
    Sendable
{
    public let hostname: String
    public let pathPrefix: String
    public let methods: [String]
    public let protocolName: HostwrightIngressRouteProtocol
    public let targetServiceName: String
    public let targetServiceUUIDs: [String]
    public let targetPort: Int
    public let backends: [ProjectIngressBackend]
    public let clusterTarget: ProjectClusterServiceTarget?

    public init(
        hostname: String,
        pathPrefix: String,
        methods: [String],
        protocolName: HostwrightIngressRouteProtocol,
        targetServiceName: String,
        targetServiceUUIDs: [String],
        targetPort: Int,
        backends: [ProjectIngressBackend],
        clusterTarget: ProjectClusterServiceTarget? = nil
    ) {
        self.hostname = hostname
        self.pathPrefix = pathPrefix
        self.methods = methods.sorted()
        self.protocolName = protocolName
        self.targetServiceName = targetServiceName
        self.targetServiceUUIDs = targetServiceUUIDs.sorted()
        self.targetPort = targetPort
        self.clusterTarget = clusterTarget
        self.backends = backends.sorted(
            by: ProjectIngressBackend.canonicalPrecedes
        )
    }

    public static func canonicalPrecedes(
        _ lhs: Self,
        _ rhs: Self
    ) -> Bool {
        lhs.canonicalFields.lexicographicallyPrecedes(rhs.canonicalFields)
    }

    private var canonicalFields: [String] {
        [
            hostname, pathPrefix, protocolName.rawValue, methods.joined(separator: ","), targetServiceName,
            targetServiceUUIDs.joined(separator: ","), String(format: "%05d", targetPort)
        ]
    }
}

public struct ProjectIngressListenerBinding:
    Codable,
    Equatable,
    Sendable
{
    public let name: String
    public let bindAddress: String
    public let port: Int
    public let exposure: HostwrightPortExposurePolicy
    public let certificate: String?
    public let peerIdentities: [HostwrightMutualTLSIdentity]
    public let routes: [ProjectIngressRouteBinding]

    public init(
        name: String,
        bindAddress: String,
        port: Int,
        exposure: HostwrightPortExposurePolicy,
        certificate: String? = nil,
        peerIdentities: [HostwrightMutualTLSIdentity] = [],
        routes: [ProjectIngressRouteBinding]
    ) {
        self.name = name
        self.bindAddress = bindAddress
        self.port = port
        self.exposure = exposure
        self.certificate = certificate
        self.peerIdentities = peerIdentities.sorted { $0.uriSAN < $1.uriSAN }
        self.routes = routes.sorted(
            by: ProjectIngressRouteBinding.canonicalPrecedes
        )
    }

    public static func canonicalPrecedes(
        _ lhs: Self,
        _ rhs: Self
    ) -> Bool {
        (lhs.bindAddress, lhs.port, lhs.name) <
            (rhs.bindAddress, rhs.port, rhs.name)
    }

    private enum CodingKeys: String, CodingKey { case name, bindAddress, port, exposure, certificate, peerIdentities, routes }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            name: try values.decode(String.self, forKey: .name),
            bindAddress: try values.decode(String.self, forKey: .bindAddress),
            port: try values.decode(Int.self, forKey: .port),
            exposure: try values.decode(HostwrightPortExposurePolicy.self, forKey: .exposure),
            certificate: try values.decodeIfPresent(String.self, forKey: .certificate),
            peerIdentities: try values.decodeIfPresent([HostwrightMutualTLSIdentity].self, forKey: .peerIdentities) ?? [],
            routes: try values.decode([ProjectIngressRouteBinding].self, forKey: .routes)
        )
    }
}

/// A fully materialized certificate request.  This deliberately contains only
/// certificate selection metadata; private material stays outside DNS state.
public struct ProjectCertificateRequestBinding: Codable, Equatable, Sendable {
    public let name: String
    public let certificateUUID: String
    public let source: HostwrightCertificateSourceKind
    public let identitySHA256: String?
    public let issuer: String?
    public let renewBeforeSeconds: Int
    public let validitySeconds: Int
    public let statusPolicy: HostwrightCertificateStatusPolicy
    public let dnsNames: [String]
    public let identityRole: HostwrightIdentityRole
    public let peerIdentities: [HostwrightMutualTLSIdentity]

    public init(name: String, certificateUUID: String, source: HostwrightCertificateSourceKind, identitySHA256: String? = nil, issuer: String? = nil, renewBeforeSeconds: Int, validitySeconds: Int, statusPolicy: HostwrightCertificateStatusPolicy, dnsNames: [String], identityRole: HostwrightIdentityRole = .ingress, peerIdentities: [HostwrightMutualTLSIdentity] = []) {
        self.name = name
        self.certificateUUID = certificateUUID
        self.source = source
        self.identitySHA256 = identitySHA256
        self.issuer = issuer
        self.renewBeforeSeconds = renewBeforeSeconds
        self.validitySeconds = validitySeconds
        self.statusPolicy = statusPolicy
        self.dnsNames = dnsNames
        self.identityRole = identityRole
        self.peerIdentities = Array(Set(peerIdentities)).sorted {
            $0.uriSAN < $1.uriSAN
        }
    }

    public static func canonicalPrecedes(_ lhs: Self, _ rhs: Self) -> Bool {
        [lhs.name, lhs.certificateUUID, lhs.source.rawValue,
         lhs.identitySHA256 ?? "", lhs.issuer ?? "",
         String(format: "%010d", lhs.renewBeforeSeconds),
         String(format: "%010d", lhs.validitySeconds), lhs.statusPolicy.rawValue,
         lhs.dnsNames.joined(separator: ","), lhs.identityRole.rawValue,
         lhs.peerIdentities.map(\.uriSAN).joined(separator: ",")]
        .lexicographicallyPrecedes(
            [rhs.name, rhs.certificateUUID, rhs.source.rawValue,
             rhs.identitySHA256 ?? "", rhs.issuer ?? "",
             String(format: "%010d", rhs.renewBeforeSeconds),
             String(format: "%010d", rhs.validitySeconds), rhs.statusPolicy.rawValue,
             rhs.dnsNames.joined(separator: ","), rhs.identityRole.rawValue,
             rhs.peerIdentities.map(\.uriSAN).joined(separator: ",")]
        )
    }

    private enum CodingKeys: String, CodingKey { case name, certificateUUID, source, identitySHA256, issuer, renewBeforeSeconds, validitySeconds, statusPolicy, dnsNames, identityRole, peerIdentities }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            name: try values.decode(String.self, forKey: .name),
            certificateUUID: try values.decode(String.self, forKey: .certificateUUID),
            source: try values.decode(HostwrightCertificateSourceKind.self, forKey: .source),
            identitySHA256: try values.decodeIfPresent(String.self, forKey: .identitySHA256),
            issuer: try values.decodeIfPresent(String.self, forKey: .issuer),
            renewBeforeSeconds: try values.decode(Int.self, forKey: .renewBeforeSeconds),
            validitySeconds: try values.decode(Int.self, forKey: .validitySeconds),
            statusPolicy: try values.decode(HostwrightCertificateStatusPolicy.self, forKey: .statusPolicy),
            dnsNames: try values.decode([String].self, forKey: .dnsNames),
            identityRole: try values.decodeIfPresent(HostwrightIdentityRole.self, forKey: .identityRole) ?? .ingress,
            peerIdentities: try values.decodeIfPresent([HostwrightMutualTLSIdentity].self, forKey: .peerIdentities) ?? []
        )
    }
}

public struct ProjectDNSOptions: Codable, Equatable, Sendable {
    public let ttlSeconds: Int
    public let negativeTTLSeconds: Int
    public let upstreams: [String]
    public let searchDomains: [String]

    public init(
        ttlSeconds: Int = 30,
        negativeTTLSeconds: Int = 5,
        upstreams: [String] = [],
        searchDomains: [String] = []
    ) {
        self.ttlSeconds = ttlSeconds
        self.negativeTTLSeconds = negativeTTLSeconds
        self.upstreams = upstreams
        self.searchDomains = searchDomains
    }
}

public struct ProjectDNSPlan: Codable, Equatable, Sendable {
    public let projectUUID: String
    public let zone: String
    public let records: [ProjectDNSRecord]
    public let hostAccessBindings: [ProjectDNSHostAccessBinding]
    public let ingressBindings: [ProjectIngressListenerBinding]
    public let certificateBindings:
        [ProjectCertificateRequestBinding]
    public let networkPolicyDesiredSHA256: String?
    public let ttlSeconds: Int
    public let negativeTTLSeconds: Int
    public let upstreams: [String]
    public let searchDomains: [String]
    public let corefile: String
    public let searchDirective: String

    public init(
        projectUUID: String,
        zone: String,
        records: [ProjectDNSRecord],
        hostAccessBindings: [ProjectDNSHostAccessBinding] = [],
        ingressBindings: [ProjectIngressListenerBinding] = [],
        certificateBindings:
            [ProjectCertificateRequestBinding] = [],
        networkPolicyDesiredSHA256: String? = nil,
        ttlSeconds: Int,
        negativeTTLSeconds: Int,
        upstreams: [String],
        searchDomains: [String],
        corefile: String,
        searchDirective: String
    ) {
        self.projectUUID = projectUUID
        self.zone = zone
        self.records = records
        self.hostAccessBindings = hostAccessBindings.sorted(
            by: ProjectDNSHostAccessBinding.canonicalPrecedes
        )
        self.ingressBindings = ingressBindings.sorted(
            by: ProjectIngressListenerBinding.canonicalPrecedes
        )
        self.certificateBindings = certificateBindings.sorted(
            by: ProjectCertificateRequestBinding.canonicalPrecedes
        )
        self.networkPolicyDesiredSHA256 =
            networkPolicyDesiredSHA256
        self.ttlSeconds = ttlSeconds
        self.negativeTTLSeconds = negativeTTLSeconds
        self.upstreams = upstreams
        self.searchDomains = searchDomains
        self.corefile = corefile
        self.searchDirective = searchDirective
    }

    private enum CodingKeys: String, CodingKey {
        case projectUUID
        case zone
        case records
        case hostAccessBindings
        case ingressBindings
        case certificateBindings
        case networkPolicyDesiredSHA256
        case ttlSeconds
        case negativeTTLSeconds
        case upstreams
        case searchDomains
        case corefile
        case searchDirective
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            projectUUID: try values.decode(
                String.self,
                forKey: .projectUUID
            ),
            zone: try values.decode(String.self, forKey: .zone),
            records: try values.decode(
                [ProjectDNSRecord].self,
                forKey: .records
            ),
            hostAccessBindings: try values.decodeIfPresent(
                [ProjectDNSHostAccessBinding].self,
                forKey: .hostAccessBindings
            ) ?? [],
            ingressBindings: try values.decodeIfPresent(
                [ProjectIngressListenerBinding].self,
                forKey: .ingressBindings
            ) ?? [],
            certificateBindings: try values.decodeIfPresent(
                [ProjectCertificateRequestBinding].self,
                forKey: .certificateBindings
            ) ?? [],
            networkPolicyDesiredSHA256: try values.decodeIfPresent(
                String.self,
                forKey: .networkPolicyDesiredSHA256
            ),
            ttlSeconds: try values.decode(
                Int.self,
                forKey: .ttlSeconds
            ),
            negativeTTLSeconds: try values.decode(
                Int.self,
                forKey: .negativeTTLSeconds
            ),
            upstreams: try values.decode(
                [String].self,
                forKey: .upstreams
            ),
            searchDomains: try values.decode(
                [String].self,
                forKey: .searchDomains
            ),
            corefile: try values.decode(
                String.self,
                forKey: .corefile
            ),
            searchDirective: try values.decode(
                String.self,
                forKey: .searchDirective
            )
        )
    }
}

public enum ProjectDNSPlanningError:
    Error,
    Equatable,
    CustomStringConvertible,
    Sendable
{
    case invalidProjectUUID(String)
    case invalidName(kind: String, value: String)
    case duplicateName(kind: String, value: String)
    case nameConflict(name: String, firstOwner: String, secondOwner: String)
    case invalidAddress(family: String, value: String)
    case invalidHostAccess(String)
    case invalidIngress(String)
    case invalidTTL(kind: String, value: Int, range: ClosedRange<Int>)
    case limitExceeded(kind: String, limit: Int)

    public var description: String {
        switch self {
        case .invalidProjectUUID(let value):
            return "Project DNS requires a canonical UUID; received '\(value)'."
        case .invalidName(let kind, let value):
            return "Invalid \(kind) DNS name '\(value)'."
        case .duplicateName(let kind, let value):
            return "Duplicate \(kind) DNS name '\(value)'."
        case .nameConflict(let name, let firstOwner, let secondOwner):
            return "DNS name '\(name)' is owned by both '\(firstOwner)' and '\(secondOwner)'."
        case .invalidAddress(let family, let value):
            return "Invalid \(family) address '\(value)'."
        case .invalidHostAccess(let message):
            return "Invalid host-access binding: \(message)."
        case .invalidIngress(let message):
            return "Invalid ingress binding: \(message)."
        case .invalidTTL(let kind, let value, let range):
            return "\(kind) TTL \(value) must be within \(range.lowerBound)...\(range.upperBound) seconds."
        case .limitExceeded(let kind, let limit):
            return "Project DNS \(kind) exceeds the limit of \(limit)."
        }
    }
}

public enum ProjectDNSPlanner {
    public static let zoneSuffix = "hostwright.internal"
    public static let ttlRange = 1...300
    public static let negativeTTLRange = 1...60
    public static let maximumServices = 1_000
    public static let maximumReplicas = 10_000
    public static let maximumRecords = 100_000
    public static let maximumUpstreams = 8
    public static let maximumAdditionalSearchDomains = 5

    public static func makePlan(
        projectUUID: String,
        services: [ProjectDNSService],
        hostAccessBindings: [ProjectDNSHostAccessBinding] = [],
        ingressBindings: [ProjectIngressListenerBinding] = [],
        certificateBindings:
            [ProjectCertificateRequestBinding] = [],
        networkPolicyDesiredSHA256: String? = nil,
        options: ProjectDNSOptions = ProjectDNSOptions()
    ) throws -> ProjectDNSPlan {
        let canonicalProjectUUID = try canonicalProjectUUID(projectUUID)
        guard ttlRange.contains(options.ttlSeconds) else {
            throw ProjectDNSPlanningError.invalidTTL(
                kind: "positive",
                value: options.ttlSeconds,
                range: ttlRange
            )
        }
        guard negativeTTLRange.contains(options.negativeTTLSeconds) else {
            throw ProjectDNSPlanningError.invalidTTL(
                kind: "negative",
                value: options.negativeTTLSeconds,
                range: negativeTTLRange
            )
        }
        let canonicalHostAccess = try canonicalHostAccessBindings(hostAccessBindings, projectUUID: canonicalProjectUUID)
        let clusterGateways = canonicalHostAccess.compactMap { binding in
            binding.clusterTarget.map { (service: $0.serviceName, address: binding.listenAddress) }
        }
        guard Set(clusterGateways.map(\.address)).count <= 1 else {
            throw ProjectDNSPlanningError.invalidHostAccess("cluster services must share one project gateway")
        }
        let gatewayAddresses = Dictionary(grouping: clusterGateways, by: \.service).compactMapValues { $0.first?.address }
        let localNames = Set(services.map(\.name))
        let services = services + gatewayAddresses.keys.filter { !localNames.contains($0) }.map {
            ProjectDNSService(name: $0, replicas: [])
        }
        guard services.count <= maximumServices else {
            throw ProjectDNSPlanningError.limitExceeded(
                kind: "service count",
                limit: maximumServices
            )
        }

        let zone = "\(canonicalProjectUUID).\(zoneSuffix)"
        let canonicalUpstreams = try canonicalUpstreams(options.upstreams)
        let canonicalSearchDomains = try canonicalSearchDomains(
            projectZone: zone,
            additional: options.searchDomains
        )
        let records = try records(
            zone: zone,
            services: services,
            gatewayAddresses: gatewayAddresses,
            ttlSeconds: options.ttlSeconds
        )
        let canonicalIngress = ingressBindings.sorted(
            by: ProjectIngressListenerBinding.canonicalPrecedes
        )
        let canonicalCertificates = certificateBindings.sorted(
            by: ProjectCertificateRequestBinding.canonicalPrecedes
        )

        return ProjectDNSPlan(
            projectUUID: canonicalProjectUUID,
            zone: zone,
            records: records,
            hostAccessBindings: canonicalHostAccess,
            ingressBindings: canonicalIngress,
            certificateBindings: canonicalCertificates,
            networkPolicyDesiredSHA256:
                networkPolicyDesiredSHA256,
            ttlSeconds: options.ttlSeconds,
            negativeTTLSeconds: options.negativeTTLSeconds,
            upstreams: canonicalUpstreams,
            searchDomains: canonicalSearchDomains,
            corefile: renderCorefile(
                zone: zone,
                records: records,
                ttlSeconds: options.ttlSeconds,
                negativeTTLSeconds: options.negativeTTLSeconds,
                upstreams: canonicalUpstreams,
                hostAccessBindings: canonicalHostAccess
            ),
            searchDirective: "search \(canonicalSearchDomains.joined(separator: " "))"
        )
    }

    private static func canonicalProjectUUID(_ value: String) throws -> String {
        guard value == value.trimmingCharacters(in: .whitespacesAndNewlines),
              let parsed = UUID(uuidString: value) else {
            throw ProjectDNSPlanningError.invalidProjectUUID(value)
        }
        let canonical = parsed.uuidString.lowercased()
        guard value.lowercased() == canonical else {
            throw ProjectDNSPlanningError.invalidProjectUUID(value)
        }
        return canonical
    }

    private static func records(
        zone: String,
        services: [ProjectDNSService],
        gatewayAddresses: [String: String],
        ttlSeconds: Int
    ) throws -> [ProjectDNSRecord] {
        var serviceNames = Set<String>()
        for service in services {
            try validateLabel(service.name, kind: "service")
            guard serviceNames.insert(service.name).inserted else {
                throw ProjectDNSPlanningError.duplicateName(
                    kind: "service",
                    value: service.name
                )
            }
        }

        var aliasOwners: [String: String] = [:]
        var replicaCount = 0
        var result = Set<ProjectDNSRecord>()

        for service in services.sorted(by: { $0.name < $1.name }) {
            var replicaNames = Set<String>()
            for alias in service.aliases {
                try validateLabel(alias, kind: "alias")
                if serviceNames.contains(alias) {
                    throw ProjectDNSPlanningError.nameConflict(
                        name: alias,
                        firstOwner: "service:\(alias)",
                        secondOwner: "alias:\(service.name)"
                    )
                }
                if let owner = aliasOwners[alias] {
                    throw ProjectDNSPlanningError.nameConflict(
                        name: alias,
                        firstOwner: "alias:\(owner)",
                        secondOwner: "alias:\(service.name)"
                    )
                }
                aliasOwners[alias] = service.name
            }

            if let gateway = gatewayAddresses[service.name] {
                for name in [service.name] + service.aliases {
                    result.insert(.init(name: "\(name).\(zone).", type: .a, address: gateway, ttlSeconds: ttlSeconds))
                }
                guard result.count <= maximumRecords else {
                    throw ProjectDNSPlanningError.limitExceeded(kind: "record count", limit: maximumRecords)
                }
            }

            replicaCount += service.replicas.count
            guard replicaCount <= maximumReplicas else {
                throw ProjectDNSPlanningError.limitExceeded(
                    kind: "replica count",
                    limit: maximumReplicas
                )
            }

            for replica in service.replicas.sorted(by: { $0.name < $1.name }) {
                try validateLabel(replica.name, kind: "replica")
                guard replicaNames.insert(replica.name).inserted else {
                    throw ProjectDNSPlanningError.duplicateName(
                        kind: "replica in service '\(service.name)'",
                        value: replica.name
                    )
                }

                let ipv4 = try canonicalAddresses(
                    replica.ipv4Addresses,
                    family: .a
                )
                let ipv6 = try canonicalAddresses(
                    replica.ipv6Addresses,
                    family: .aaaa
                )
                guard replica.isReady else {
                    continue
                }

                let names = [
                    "\(service.name).\(zone).",
                    "\(replica.name).\(service.name).\(zone)."
                ] + service.aliases.map { "\($0).\(zone)." }

                for name in names {
                    for address in ipv4 {
                        result.insert(
                            ProjectDNSRecord(
                                name: name,
                                type: .a,
                                address: address,
                                ttlSeconds: ttlSeconds
                            )
                        )
                    }
                    for address in ipv6 {
                        result.insert(
                            ProjectDNSRecord(
                                name: name,
                                type: .aaaa,
                                address: address,
                                ttlSeconds: ttlSeconds
                            )
                        )
                    }
                }

                guard result.count <= maximumRecords else {
                    throw ProjectDNSPlanningError.limitExceeded(
                        kind: "record count",
                        limit: maximumRecords
                    )
                }
            }
        }

        return result.sorted {
            if $0.name != $1.name {
                return $0.name < $1.name
            }
            if $0.type != $1.type {
                return $0.type.sortOrder < $1.type.sortOrder
            }
            return $0.address < $1.address
        }
    }

    private static func validateLabel(_ value: String, kind: String) throws {
        guard HostwrightNetworkIdentity.isValidManifestName(value) else {
            throw ProjectDNSPlanningError.invalidName(kind: kind, value: value)
        }
    }

    private static func canonicalAddresses(
        _ values: [String],
        family: ProjectDNSRecordType
    ) throws -> [String] {
        var result = Set<String>()
        for value in values {
            let canonical: String?
            switch family {
            case .a:
                canonical = canonicalIPv4(value)
            case .aaaa:
                canonical = canonicalIPv6(value)
            }
            guard let canonical else {
                throw ProjectDNSPlanningError.invalidAddress(
                    family: family.rawValue,
                    value: value
                )
            }
            result.insert(canonical)
        }
        return result.sorted()
    }

    private static func canonicalUpstreams(_ values: [String]) throws -> [String] {
        guard values.count <= maximumUpstreams else {
            throw ProjectDNSPlanningError.limitExceeded(
                kind: "upstream count",
                limit: maximumUpstreams
            )
        }
        var result = Set<String>()
        for value in values {
            guard let address = canonicalIPv4(value) ?? canonicalIPv6(value) else {
                throw ProjectDNSPlanningError.invalidAddress(
                    family: "upstream",
                    value: value
                )
            }
            result.insert(address)
        }
        return result.sorted()
    }

    private static func canonicalSearchDomains(
        projectZone: String,
        additional: [String]
    ) throws -> [String] {
        guard additional.count <= maximumAdditionalSearchDomains else {
            throw ProjectDNSPlanningError.limitExceeded(
                kind: "additional search-domain count",
                limit: maximumAdditionalSearchDomains
            )
        }
        var domains = Set<String>()
        for domain in additional {
            guard validDomain(domain) else {
                throw ProjectDNSPlanningError.invalidName(
                    kind: "search-domain",
                    value: domain
                )
            }
            domains.insert(domain)
        }
        domains.remove(projectZone)
        return [projectZone] + domains.sorted()
    }

    private static func validDomain(_ value: String) -> Bool {
        guard !value.isEmpty,
              value.utf8.count <= 253,
              value == value.lowercased(),
              value == value.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.hasSuffix(".") else {
            return false
        }
        return value.split(separator: ".", omittingEmptySubsequences: false)
            .allSatisfy {
                HostwrightNetworkIdentity.isValidManifestName(String($0))
            }
    }

    static func canonicalIPv4(_ value: String) -> String? {
        guard value == value.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            return nil
        }
        var address = in_addr()
        guard value.withCString({
            inet_pton(AF_INET, $0, &address)
        }) == 1 else {
            return nil
        }
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &address, &buffer, socklen_t(buffer.count)) != nil else {
            return nil
        }
        let canonical = string(from: buffer)
        return canonical == value ? canonical : nil
    }

    private static func canonicalIPv6(_ value: String) -> String? {
        guard value == value.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty,
              !value.contains("%") else {
            return nil
        }
        var address = in6_addr()
        guard value.withCString({
            inet_pton(AF_INET6, $0, &address)
        }) == 1 else {
            return nil
        }
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &address, &buffer, socklen_t(buffer.count)) != nil else {
            return nil
        }
        return string(from: buffer)
    }

    private static func string(from buffer: [CChar]) -> String {
        String(
            decoding: buffer.prefix(while: { $0 != 0 }).map {
                UInt8(bitPattern: $0)
            },
            as: UTF8.self
        )
    }

    private static func renderCorefile(
        zone: String,
        records: [ProjectDNSRecord],
        ttlSeconds: Int,
        negativeTTLSeconds: Int,
        upstreams: [String],
        hostAccessBindings: [ProjectDNSHostAccessBinding]
    ) -> String {
        var lines = [
            "\(zone):53 {",
            "    errors",
            "    reload 2s",
            "    hosts /dev/null \(zone) {"
        ]
        for record in records {
            lines.append("        \(record.address) \(record.name)")
        }
        lines.append(contentsOf: [
            "        ttl \(ttlSeconds)",
            "        no_reverse",
            "        reload 0s",
            "    }",
            "    cache {",
            "        success 1024 \(ttlSeconds) 0",
            "        denial 1024 \(negativeTTLSeconds) 0",
            "    }",
            "}"
        ])

        let forwardTargets = upstreams.isEmpty
            ? "/etc/resolv.conf"
            : upstreams.joined(separator: " ")
        lines.append(contentsOf: [".:53 {", "    errors"])
        let hostAliases = hostAccessBindings.filter { $0.clusterTarget == nil }
        if !hostAliases.isEmpty {
            lines.append("    hosts /dev/null {")
            var renderedHosts = Set<String>()
            for binding in hostAliases {
                let record =
                    "\(binding.listenAddress)\u{0}\(binding.hostname)"
                if renderedHosts.insert(record).inserted {
                    lines.append(
                        "        \(binding.listenAddress) \(binding.hostname)"
                    )
                }
            }
            lines.append(contentsOf: [
                "        ttl \(ttlSeconds)",
                "        no_reverse",
                "        reload 0s",
                "        fallthrough",
                "    }"
            ])
        }
        lines.append(contentsOf: [
            "    forward . \(forwardTargets)",
            "    cache {",
            "        success 1024 \(ttlSeconds) 0",
            "        denial 1024 \(negativeTTLSeconds) 0",
            "    }",
            "}"
        ])
        return lines.joined(separator: "\n") + "\n"
    }
}
