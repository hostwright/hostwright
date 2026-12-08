import Darwin
import Foundation
import HostwrightState
import Network
@preconcurrency import Security

struct QUICTLSProfile<Peer: Sendable>: Sendable {
    let applicationProtocols: [String]
    let configure: @Sendable (sec_protocol_options_t, DispatchQueue) throws -> Void
    let authenticate: @Sendable (sec_protocol_metadata_t, String) throws -> Peer
}

func quicParameters<Peer: Sendable>(
    tls: QUICTLSProfile<Peer>, queue: DispatchQueue, idleSeconds: Int
) throws -> NWParameters {
    let options = NWProtocolQUIC.Options(alpn: tls.applicationProtocols)
    options.direction = .bidirectional
    options.idleTimeout = idleSeconds * 1_000
    options.initialMaxData = 1_048_576
    options.initialMaxStreamDataBidirectionalLocal = 262_144
    options.initialMaxStreamDataBidirectionalRemote = 262_144
    // Network.framework can allocate an implicit stream alongside application streams.
    options.initialMaxStreamsBidirectional = ClusterQUICLink.maximumNativeStreamsPerPeer
    options.initialMaxStreamsUnidirectional = 0
    try tls.configure(options.securityProtocolOptions, queue)
    return NWParameters(quic: options)
}

func quicPeerAddress(_ group: NWConnectionGroup) -> String? {
    guard let members = (group.descriptor as? NWMultiplexGroup)?.members, members.count == 1,
          case .hostPort(let host, _) = members[0] else { return nil }
    switch host {
    case .ipv4:
        return host.debugDescription
    case .ipv6:
        return host.debugDescription.split(separator: "%", maxSplits: 1).first.map(String.init)
    case .name:
        return nil
    @unknown default:
        return nil
    }
}

struct EnrolledTLSObservation: Sendable {
    let peer: ClusterLinkTLSPeer
    let tracesHandshake: Bool
}

func enrolledTLS(
    _ adapter: ClusterNodeAgentTransportSecurityAdapter, traceHandshake: Bool
) -> QUICTLSProfile<EnrolledTLSObservation> {
    let tls = ClusterLinkTLSConfiguration(adapter: adapter, traceHandshake: traceHandshake)
    return QUICTLSProfile(
        applicationProtocols: tls.applicationProtocols,
        configure: { try tls.configure($0, verificationQueue: $1) },
        authenticate: { metadata, protocolName in
            try EnrolledTLSObservation(peer: tls.authenticatedPeer(from: metadata),
                tracesHandshake: protocolName == ClusterLinkTLSConfiguration.tracedApplicationProtocol)
        }
    )
}

struct EnrollmentTLSObservation: Sendable {
    let peer: ClusterEnrollmentQUICLink.Peer
    let channelBinding: Data
    let receiptOnly: Bool
    let tracesHandshake: Bool
}

struct QUICEnrollmentTLS: Sendable {
    enum LocalIdentity: Sendable {
        case control(ClusterCertificateIdentityHandle)
        case worker(ClusterEnrollmentTLSIdentity)
    }

    private static let exporterLabel = "EXPORTER-Hostwright-Enrollment-v1"
    private static let receiptExporterLabel = "EXPORTER-Hostwright-Enrollment-Receipt-v1"
    private static let receiptApplicationProtocol = "hostwright-cluster-enrollment-receipt/1"
    private static let tracedApplicationProtocol = "hostwright-cluster-enrollment/2"
    private static let tracedReceiptApplicationProtocol = "hostwright-cluster-enrollment-receipt/2"
    let invitation: ClusterEnrollmentInvitation
    let identity: LocalIdentity
    let receiptOnly: Bool
    let traceHandshake: Bool

    init(invitation: ClusterEnrollmentInvitation, identity: LocalIdentity, receiptOnly: Bool = false, traceHandshake: Bool = true) {
        self.invitation = invitation
        self.identity = identity
        self.receiptOnly = receiptOnly
        self.traceHandshake = traceHandshake
    }

    private var tracedProtocol: String {
        receiptOnly ? Self.tracedReceiptApplicationProtocol : Self.tracedApplicationProtocol
    }

    private var applicationProtocols: [String] {
        let legacy = receiptOnly ? Self.receiptApplicationProtocol : ClusterEnrollmentTLS.applicationProtocol
        return traceHandshake ? [tracedProtocol, legacy] : [legacy]
    }

    func profile(at now: Date = Date()) throws -> QUICTLSProfile<EnrollmentTLSObservation> {
        switch identity {
        case .control(let handle):
            _ = try ClusterEnrollmentTLS.verifyControl(
                chain: [handle.credential.certificateDER] + handle.certificateChain.map { SecCertificateCopyData($0) as Data },
                invitation: invitation, receiptOnly: receiptOnly, now: now
            )
        case .worker(let handle):
            var leaf: SecCertificate?
            guard SecIdentityCopyCertificate(handle.securityIdentity, &leaf) == errSecSuccess, let leaf else {
                throw ClusterEnrollmentTLSError.identityUnavailable
            }
            let peer = try ClusterEnrollmentTLS.verifyWorker(
                chain: [SecCertificateCopyData(leaf) as Data], invitation: invitation, receiptOnly: receiptOnly, now: now
            )
            guard peer.certificateSHA256 == handle.certificateSHA256 else {
                throw ClusterEnrollmentTLSError.identityUnavailable
            }
        }
        return QUICTLSProfile(
            applicationProtocols: applicationProtocols,
            configure: { try configure($0, queue: $1) },
            authenticate: { try authenticate($0, applicationProtocol: $1) }
        )
    }

    private func configure(_ options: sec_protocol_options_t, queue: DispatchQueue) throws {
        let wireIdentity: sec_identity_t?
        switch identity {
        case .control(let handle):
            wireIdentity = sec_identity_create_with_certificates(handle.identity, handle.certificateChain as CFArray)
        case .worker(let handle):
            wireIdentity = sec_identity_create(handle.securityIdentity)
        }
        guard let wireIdentity else { throw ClusterEnrollmentTLSError.identityUnavailable }
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv13)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv13)
        sec_protocol_options_set_peer_authentication_required(options, true)
        sec_protocol_options_set_tls_resumption_enabled(options, false)
        sec_protocol_options_set_tls_tickets_enabled(options, false)
        sec_protocol_options_set_local_identity(options, wireIdentity)
        sec_protocol_options_set_verify_block(options, { _, wireTrust, complete in
            let trust = sec_trust_copy_ref(wireTrust).takeRetainedValue()
            guard SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
                  let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
                  (1...2).contains(chain.count) else {
                complete(false)
                return
            }
            complete((try? verify(chain.map { SecCertificateCopyData($0) as Data })) != nil)
        }, queue)
    }

    private func authenticate(_ metadata: sec_protocol_metadata_t, applicationProtocol: String) throws -> EnrollmentTLSObservation {
        guard sec_protocol_metadata_get_negotiated_tls_protocol_version(metadata) == .TLSv13,
              let protocolName = sec_protocol_metadata_copy_negotiated_protocol(metadata) else {
            throw ClusterQUICLinkError.invalidNegotiation
        }
        defer { free(UnsafeMutableRawPointer(mutating: protocolName)) }
        guard String(cString: protocolName) == applicationProtocol else {
            throw ClusterQUICLinkError.invalidNegotiation
        }
        var chain: [Data] = []
        var invalid = false
        let observed = sec_protocol_metadata_access_peer_certificate_chain(metadata) { certificate in
            guard !invalid, chain.count < 2 else { invalid = true; return }
            let der = SecCertificateCopyData(sec_certificate_copy_ref(certificate).takeRetainedValue()) as Data
            guard (1...ClusterCertificateContract.maximumCertificateBytes).contains(der.count) else {
                invalid = true
                return
            }
            chain.append(der)
        }
        guard observed, !invalid else { throw ClusterEnrollmentTLSError.unexpectedCertificateChain }
        let peer = try verify(chain)
        let label = receiptOnly ? Self.receiptExporterLabel : Self.exporterLabel
        guard let exporter = label.withCString({
            sec_protocol_metadata_create_secret(metadata, label.utf8.count, $0, 32)
        }) else { throw ClusterQUICLinkError.invalidNegotiation }
        let channelBinding = Data(exporter as DispatchData)
        guard channelBinding.count == 32 else { throw ClusterQUICLinkError.invalidNegotiation }
        return EnrollmentTLSObservation(peer: peer, channelBinding: channelBinding, receiptOnly: receiptOnly,
                                        tracesHandshake: applicationProtocol == tracedProtocol)
    }

    private func verify(_ chain: [Data]) throws -> ClusterEnrollmentQUICLink.Peer {
        switch identity {
        case .control:
            return .worker(try ClusterEnrollmentTLS.verifyWorker(chain: chain, invitation: invitation, receiptOnly: receiptOnly))
        case .worker:
            let peer = try ClusterEnrollmentTLS.verifyControl(chain: chain, invitation: invitation, receiptOnly: receiptOnly)
            return .control(peer)
        }
    }
}
