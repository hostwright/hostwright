import Darwin
import Foundation
@preconcurrency import Security

public enum ClusterLinkTLSError: Error, Equatable, Sendable {
    case identityUnavailable
    case unexpectedProtocol
    case peerCertificateUnavailable
}

public enum ClusterLinkTLSPeer: Equatable, Sendable {
    case server(ClusterCertificatePeer)
    case client(ClusterNodeAgentAuthenticatedClient)
}

/// Configures Security options for an enrolled cluster peer on a Network.framework transport.
public struct ClusterLinkTLSConfiguration: Sendable {
    public static let applicationProtocol = "hostwright-cluster-link/1"
    static let tracedApplicationProtocol = "hostwright-cluster-link/2"

    let applicationProtocols: [String]
    private let adapter: ClusterNodeAgentTransportSecurityAdapter

    public init(adapter: ClusterNodeAgentTransportSecurityAdapter) {
        self.init(adapter: adapter, traceHandshake: false)
    }

    init(adapter: ClusterNodeAgentTransportSecurityAdapter, traceHandshake: Bool) {
        self.adapter = adapter
        applicationProtocols = traceHandshake
            ? [Self.tracedApplicationProtocol, Self.applicationProtocol] : [Self.applicationProtocol]
    }

    public func configure(_ options: sec_protocol_options_t, verificationQueue: DispatchQueue) throws {
        let identity = adapter.localIdentity
        guard let wireIdentity = sec_identity_create_with_certificates(
            identity.securityIdentity,
            identity.certificateChain as CFArray
        ) else {
            throw ClusterLinkTLSError.identityUnavailable
        }

        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv13)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv13)
        for applicationProtocol in applicationProtocols {
            sec_protocol_options_add_tls_application_protocol(options, applicationProtocol)
        }
        sec_protocol_options_set_local_identity(options, wireIdentity)
        sec_protocol_options_set_peer_authentication_required(options, true)
        sec_protocol_options_set_tls_resumption_enabled(options, false)
        sec_protocol_options_set_tls_tickets_enabled(options, false)
        sec_protocol_options_set_verify_block(options, { _, wireTrust, complete in
            let trust = sec_trust_copy_ref(wireTrust).takeRetainedValue()
            guard SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
                  let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
                  (1...2).contains(chain.count),
                  let leaf = chain.first else {
                complete(false)
                return
            }
            let certificate = SecCertificateCopyData(leaf) as Data
            complete((try? authenticate(certificate)) != nil)
        }, verificationQueue)
    }

    /// Call after the connection becomes ready, before exchanging session messages.
    public func authenticatedPeer(from metadata: sec_protocol_metadata_t) throws -> ClusterLinkTLSPeer {
        guard sec_protocol_metadata_get_negotiated_tls_protocol_version(metadata) == .TLSv13,
              let protocolName = sec_protocol_metadata_copy_negotiated_protocol(metadata) else {
            throw ClusterLinkTLSError.unexpectedProtocol
        }
        defer { free(UnsafeMutableRawPointer(mutating: protocolName)) }
        guard applicationProtocols.contains(String(cString: protocolName)) else {
            throw ClusterLinkTLSError.unexpectedProtocol
        }

        var certificates = 0
        var leaf: Data?
        var invalid = false
        let hasPeer = sec_protocol_metadata_access_peer_certificate_chain(metadata) { certificate in
            guard !invalid, certificates < 2 else { invalid = true; return }
            let der = SecCertificateCopyData(sec_certificate_copy_ref(certificate).takeRetainedValue()) as Data
            guard (1...ClusterCertificateContract.maximumCertificateBytes).contains(der.count) else { invalid = true; return }
            certificates += 1
            if certificates == 1 { leaf = der }
        }
        guard hasPeer, !invalid, let leaf else { throw ClusterLinkTLSError.peerCertificateUnavailable }
        return try authenticate(leaf)
    }

    private func authenticate(_ certificateDER: Data) throws -> ClusterLinkTLSPeer {
        let now = UInt64(max(0, Date().timeIntervalSince1970) * 1_000)
        switch adapter.side {
        case .client:
            return .server(try adapter.authenticateServer(certificateDER: certificateDER, nowMilliseconds: now))
        case .server:
            return .client(try adapter.authenticateClient(certificateDER: certificateDER, nowMilliseconds: now))
        }
    }
}
