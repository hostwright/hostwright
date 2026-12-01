import Foundation
import HostwrightNetworking

public struct NetworkHelperTunnelRequest:
    Codable,
    Equatable,
    Sendable
{
    public let route: HostwrightTunnelRoute
    public let timeoutMilliseconds: Int64
    public let execution: NetworkHelperTunnelExecution?

    public init(
        route: HostwrightTunnelRoute,
        timeoutMilliseconds: Int64 = 5_000,
        execution: NetworkHelperTunnelExecution? = nil
    ) {
        self.route = route
        self.timeoutMilliseconds = timeoutMilliseconds
        self.execution = execution
    }

    func validated(
        identity: NetworkHelperDNSIdentity
    ) throws -> Self {
        guard route.projectUUID == identity.projectUUID,
              route.routeUUID == identity.dnsUUID,
              route.generation == Int64(identity.generation),
              route.fencingToken == identity.fencingToken,
              route.authenticatedEndpoints.count <=
                NetworkHelperProtocolV1.maximumTunnelEndpoints,
              (1...NetworkHelperProtocolV1
                .maximumTunnelOperationMilliseconds)
                .contains(timeoutMilliseconds),
              (try? execution?.validated(route: route)) != nil ||
                execution == nil,
              let rebuilt = try? HostwrightTunnelRoute(
                routeUUID: route.routeUUID,
                projectUUID: route.projectUUID,
                peerUUID: route.peerUUID,
                generation: route.generation,
                providerID: route.providerID,
                providerGeneration: route.providerGeneration,
                fencingToken: route.fencingToken,
                operationGroupID: route.operationGroupID,
                desiredSHA256: route.desiredSHA256,
                role: route.role,
                trust: route.trust,
                bindEndpoint: route.bindEndpoint,
                forwardEndpoint: route.forwardEndpoint,
                authenticatedEndpoints:
                    route.authenticatedEndpoints,
                relayEndpoint: route.relayEndpoint,
                maximumConnections: route.maximumConnections
              ),
              rebuilt == route else {
            throw NetworkHelperError.invalidTunnel
        }
        return self
    }
}

public enum NetworkHelperTunnelRole:
    String,
    Codable,
    Equatable,
    Sendable
{
    case listener
    case dialer
}

public struct NetworkHelperTunnelExecution:
    Codable,
    Equatable,
    Sendable
{
    public static let defaultMaximumConnections = HostwrightTunnelDeclaration.defaultMaximumConnections
    public static let connectionLimit = HostwrightTunnelDeclaration.connectionLimit

    public let role: NetworkHelperTunnelRole
    public let wireRouteUUID: String
    public let wireGeneration: Int64
    public let wireFencingToken: String
    public let localIdentitySHA256: String
    public let peerTrustAnchorSHA256: String
    public let peerCertificateSHA256: String
    public let peerDNSName: String?
    public let peerIdentityURI: String?
    public let serviceTarget: HostwrightTunnelEndpoint?
    public let localForwardEndpoint: HostwrightTunnelEndpoint?
    public let maximumConnections: Int?

    public var effectiveMaximumConnections: Int {
        maximumConnections ?? Self.defaultMaximumConnections
    }

    public init(
        role: NetworkHelperTunnelRole,
        wireRouteUUID: String,
        wireGeneration: Int64,
        wireFencingToken: String,
        localIdentitySHA256: String,
        peerTrustAnchorSHA256: String,
        peerCertificateSHA256: String,
        peerDNSName: String? = nil,
        peerIdentityURI: String? = nil,
        serviceTarget: HostwrightTunnelEndpoint? = nil,
        localForwardEndpoint: HostwrightTunnelEndpoint? = nil,
        maximumConnections: Int? = nil
    ) {
        self.role = role
        self.wireRouteUUID = wireRouteUUID
        self.wireGeneration = wireGeneration
        self.wireFencingToken = wireFencingToken
        self.localIdentitySHA256 = localIdentitySHA256
        self.peerTrustAnchorSHA256 = peerTrustAnchorSHA256
        self.peerCertificateSHA256 = peerCertificateSHA256
        self.peerDNSName = peerDNSName
        self.peerIdentityURI = peerIdentityURI
        self.serviceTarget = serviceTarget
        self.localForwardEndpoint = localForwardEndpoint
        self.maximumConnections = maximumConnections
    }

    func validated(
        route: HostwrightTunnelRoute? = nil
    ) throws -> Self {
        let fingerprints = [
            localIdentitySHA256,
            peerTrustAnchorSHA256,
            peerCertificateSHA256,
        ]
        guard fingerprints.allSatisfy(Self.isCanonicalSHA256)
                && Self.isCanonicalUUID(wireRouteUUID)
                && wireGeneration > 0
                && Self.isCanonicalUUID(wireFencingToken)
                && (1...Self.connectionLimit).contains(effectiveMaximumConnections)
        else {
            throw NetworkHelperError.invalidTunnel
        }
        switch role {
        case .listener:
            guard peerDNSName == nil,
                  let peerIdentityURI,
                  Self.isCanonicalPeerIdentity(peerIdentityURI),
                  let serviceTarget,
                  Self.isLoopback(serviceTarget.host),
                  localForwardEndpoint == nil else {
                throw NetworkHelperError.invalidTunnel
            }
        case .dialer:
            guard peerIdentityURI == nil,
                  let peerDNSName,
                  Self.isCanonicalDNSName(peerDNSName),
                  serviceTarget == nil,
                  let localForwardEndpoint,
                  Self.isLoopback(localForwardEndpoint.host)
            else {
                throw NetworkHelperError.invalidTunnel
            }
        }
        if let route {
            let expectedRole: HostwrightTunnelRole =
                role == .listener ? .listener : .dialer
            guard route.role == expectedRole,
                  route.maximumConnections == maximumConnections,
                  route.trust?.wireRouteUUID
                    == wireRouteUUID,
                  route.trust?.wireGeneration
                    == wireGeneration,
                  route.trust?.localIdentitySHA256
                    == localIdentitySHA256,
                  route.trust?.peerTrustAnchorSHA256
                    == peerTrustAnchorSHA256,
                  route.trust?.peerCertificateSHA256
                    == peerCertificateSHA256,
                  route.trust?.peerDNSName == peerDNSName,
                  route.trust?.peerIdentityURI
                    == peerIdentityURI else {
                throw NetworkHelperError.invalidTunnel
            }
            switch role {
            case .listener:
                guard route.forwardEndpoint == serviceTarget else {
                    throw NetworkHelperError.invalidTunnel
                }
            case .dialer:
                guard route.forwardEndpoint == nil,
                      route.bindEndpoint?.host ==
                        localForwardEndpoint?.host,
                      route.bindEndpoint?.port ==
                        localForwardEndpoint?.port else {
                    throw NetworkHelperError.invalidTunnel
                }
            }
        }
        return self
    }

    private static func isCanonicalSHA256(
        _ value: String
    ) -> Bool {
        value.utf8.count == 64 &&
            value.utf8.allSatisfy {
                (48...57).contains($0) ||
                    (97...102).contains($0)
            }
    }

    private static func isCanonicalUUID(
        _ value: String
    ) -> Bool {
        UUID(uuidString: value)?.uuidString.lowercased()
            == value
    }

    private static func isCanonicalDNSName(
        _ value: String
    ) -> Bool {
        guard value == value.lowercased(),
              value.utf8.count <= 253,
              !value.isEmpty else {
            return false
        }
        return value.split(separator: ".").allSatisfy {
            !$0.isEmpty &&
                $0.utf8.count <= 63 &&
                $0.first != "-" &&
                $0.last != "-" &&
                $0.utf8.allSatisfy {
                    (97...122).contains($0) ||
                        (48...57).contains($0) ||
                        $0 == 45
                }
        }
    }

    private static func isCanonicalPeerIdentity(
        _ value: String
    ) -> Bool {
        guard value.utf8.count <= 512,
              let components = URLComponents(string: value),
              components.scheme == "spiffe",
              components.host == "hostwright.internal",
              components.user == nil,
              components.password == nil,
              components.port == nil,
              components.query == nil,
              components.fragment == nil,
              components.string == value else {
            return false
        }
        return components.path.hasPrefix("/projects/")
    }

    private static func isLoopback(_ host: String) -> Bool {
        host == "127.0.0.1" ||
            host == "localhost" ||
            host == "::1"
    }
}

public struct NetworkHelperTunnelResult:
    Codable,
    Equatable,
    Sendable
{
    public let routeUUID: String
    public let generation: Int64
    public let fencingToken: String
    public let phase: HostwrightTunnelSessionPhase
    public let selectedTransport: HostwrightTunnelTransport?
    public let live: Bool
    public let reconnectAttempt: Int
    public let observedSHA256: String?
    public let reconnectDelayMilliseconds: Int?
    public let reconnects: Int
    public let keyRotations: Int
    public let rejectedFrames: Int
    public let teardownCount: Int
    public let maximumConnections: Int?

    init(
        intent: HostwrightTunnelSessionIntent,
        live: Bool,
        metrics: HostwrightTunnelMetrics? = nil,
        reconnectDelayMilliseconds: Int? = nil
    ) {
        routeUUID = intent.route.routeUUID
        generation = intent.route.generation
        fencingToken = intent.route.fencingToken
        phase = intent.phase
        selectedTransport = intent.selectedTransport
        self.live = live
        reconnectAttempt = intent.reconnectAttempt
        observedSHA256 = intent.observedSHA256
        self.reconnectDelayMilliseconds =
            reconnectDelayMilliseconds
        reconnects = metrics?.reconnects ?? 0
        keyRotations = metrics?.keyRotations ?? 0
        rejectedFrames = metrics?.rejectedFrames ?? 0
        teardownCount = metrics?.teardownCount ?? 0
        maximumConnections = Self.connectionLimit(for: intent.route)
    }

    init(
        route: HostwrightTunnelRoute,
        phase: HostwrightTunnelSessionPhase,
        selectedTransport: HostwrightTunnelTransport?,
        live: Bool,
        reconnectAttempt: Int,
        observedSHA256: String?
    ) {
        routeUUID = route.routeUUID
        generation = route.generation
        fencingToken = route.fencingToken
        self.phase = phase
        self.selectedTransport = selectedTransport
        self.live = live
        self.reconnectAttempt = reconnectAttempt
        self.observedSHA256 = observedSHA256
        reconnectDelayMilliseconds = nil
        reconnects = 0
        keyRotations = 0
        rejectedFrames = 0
        teardownCount = 0
        maximumConnections = Self.connectionLimit(for: route)
    }

    private static func connectionLimit(for route: HostwrightTunnelRoute) -> Int? {
        guard route.role != .localLoopback else { return nil }
        return route.maximumConnections ?? NetworkHelperTunnelExecution.defaultMaximumConnections
    }
}
