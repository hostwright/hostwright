import CryptoKit
import Darwin
import Foundation
import HostwrightControlPlane
import HostwrightState
import Security

public enum ClusterEnrollmentError: Error, Equatable, CustomStringConvertible, Sendable {
    case invalidToken, invalidAddress, expired, randomUnavailable, invalidProof, missingSecret, invalidCertificateRequest

    public var description: String {
        switch self {
        case .invalidToken: "The cluster enrollment token is invalid."
        case .invalidAddress: "Enrollment requires a host:port or [IPv6]:port worker address."
        case .expired: "The cluster enrollment token has expired or is outside its validity window."
        case .randomUnavailable: "Secure enrollment randomness is unavailable."
        case .invalidProof: "The enrollment proof did not authenticate this connection and key request."
        case .missingSecret: "The enrollment secret is unavailable on the control Mac."
        case .invalidCertificateRequest: "The worker certificate requests are malformed or do not match the invitation."
        }
    }
}

public struct ClusterEnrollmentProofContext: Encodable, Equatable, Sendable {
    private let channelBinding: Data
    private let challenge: Data
    private let keyRequestSHA256: Data

    init(
        channelBinding: Data, challenge: Data, keyRequestSHA256: Data
    ) throws {
        guard (32...512).contains(channelBinding.count), challenge.count == 32,
              keyRequestSHA256.count == 32 else {
            throw ClusterEnrollmentError.invalidProof
        }
        self.channelBinding = channelBinding
        self.challenge = challenge
        self.keyRequestSHA256 = keyRequestSHA256
    }
}

public struct ClusterEnrollmentToken: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable, Sendable {
    public enum Prover: String, Codable, Sendable {
        case control, worker
    }

    public let invitation: ClusterEnrollmentInvitation
    private let secret: Data

    private static let prefix = "hwjoin1."
    public static let maximumEncodedBytes = 4_096

    public var description: String { "[cluster enrollment token]" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [:]) }

    init(invitation: ClusterEnrollmentInvitation, secret: Data) throws {
        let address = try ClusterEnrollmentAddress(invitation.nodeAddress)
        guard secret.count == 32,
              invitation.nodeName.wholeMatch(of: /[a-z0-9][a-z0-9._-]{0,252}/) != nil,
              invitation.nodeName != "control",
              invitation.authoritySHA256.wholeMatch(of: /[a-f0-9]{64}/) != nil,
              invitation.authorityGeneration > 0, invitation.rejoin != false,
              invitation.controlNodeUUID != invitation.workerNodeUUID,
              invitation.isCurrent(at: invitation.issuedAtMilliseconds),
              invitation.nodeAddress == address.value else {
            throw ClusterEnrollmentError.invalidToken
        }
        self.invitation = invitation
        self.secret = secret
    }

    public init(standardInput: Data, now: Date = Date()) throws {
        try self.init(standardInput: standardInput, now: now, recoverExpiredRejoin: false)
    }

    package init(standardInput: Data, now: Date, recoverExpiredRejoin: Bool) throws {
        guard standardInput.count <= Self.maximumEncodedBytes,
              let text = String(data: standardInput, encoding: .utf8) else {
            throw ClusterEnrollmentError.invalidToken
        }
        let encoded = text.trimmingCharacters(in: .newlines)
        guard encoded.hasPrefix(Self.prefix) else { throw ClusterEnrollmentError.invalidToken }
        let body = encoded.dropFirst(Self.prefix.count)
        guard body.wholeMatch(of: /[A-Za-z0-9_-]+/) != nil else { throw ClusterEnrollmentError.invalidToken }

        let base64 = body.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padding = (4 - base64.utf8.count % 4) % 4
        guard let data = Data(base64Encoded: base64 + String(repeating: "=", count: padding)),
              let payload = try? JSONDecoder().decode(Transfer.self, from: data) else {
            throw ClusterEnrollmentError.invalidToken
        }
        try self.init(invitation: payload.invitation, secret: payload.secret)
        guard try exportForOperator() == encoded else { throw ClusterEnrollmentError.invalidToken }
        let timestamp = try Self.milliseconds(now)
        try validate(at: now, receiptOnly: recoverExpiredRejoin && timestamp >= invitation.expiresAtMilliseconds)
    }

    public func exportForOperator() throws -> String {
        let payload = try ControlPlaneCanonicalJSON.encode(Transfer(invitation: invitation, secret: secret))
        return Self.prefix + payload.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public func proof(
        by prover: Prover, context: ClusterEnrollmentProofContext, now: Date = Date()
    ) throws -> Data {
        try validateCurrent(at: now)
        let code = HMAC<SHA256>.authenticationCode(
            for: try proofInput(prover, context), using: SymmetricKey(data: secret)
        )
        return Data(code)
    }

    public func verify(
        proof: Data, by prover: Prover, context: ClusterEnrollmentProofContext, now: Date = Date()
    ) throws {
        try validateCurrent(at: now)
        guard proof.count == 32, HMAC<SHA256>.isValidAuthenticationCode(
            proof, authenticating: try proofInput(prover, context), using: SymmetricKey(data: secret)
        ) else {
            throw ClusterEnrollmentError.invalidProof
        }
    }

    public func verifyControlPeer(certificateDER: Data, authorityDER: Data, now: Date = Date()) throws {
        try validateCurrent(at: now)
        _ = try pinnedVerifier(authorityDER: authorityDER).verify(
            peerCertificateDER: certificateDER,
            expectedIdentity: certificateIdentity(node: invitation.controlNodeUUID, role: .nodeAgentClient),
            nowMilliseconds: UInt64(Self.milliseconds(now))
        )
    }

    func pinnedVerifier(authorityDER: Data) throws -> ClusterMutualTLSVerifier {
        guard let generationValue = UInt64(exactly: invitation.authorityGeneration) else {
            throw ClusterEnrollmentError.invalidToken
        }
        let clusterID = ClusterID(uuid: invitation.clusterUUID)
        let generation = try ClusterCertificateGeneration(generationValue)
        let authority = try ClusterCertificateAuthority(clusterID: clusterID, generation: generation, certificateDER: authorityDER)
        guard authority.certificateSHA256 == invitation.authoritySHA256 else {
            throw ClusterCertificateError.certificateTrustRejected
        }
        return try ClusterMutualTLSVerifier(trustBundle: ClusterCertificateTrustBundle(
            clusterID: clusterID, activeGeneration: generation, authorities: [authority]
        ))
    }
    func certificateIdentity(node: UUID, role: ClusterCertificateRole) throws -> ClusterCertificateIdentity {
        try ClusterCertificateIdentity(
            clusterID: ClusterID(uuid: invitation.clusterUUID), nodeID: ClusterNodeID(uuid: node), role: role,
            generation: ClusterCertificateGeneration(UInt64(invitation.authorityGeneration))
        )
    }

    func validateCurrent(at date: Date) throws {
        try validate(at: date, receiptOnly: false)
    }

    func validate(at date: Date, receiptOnly: Bool) throws {
        let timestamp = try Self.milliseconds(date)
        let valid = receiptOnly ? invitation.allowsRejoinReceipt(at: timestamp) : invitation.isCurrent(at: timestamp)
        guard valid else { throw ClusterEnrollmentError.expired }
    }

    package static func milliseconds(_ date: Date) throws -> Int64 {
        guard let value = Int64(exactly: (date.timeIntervalSince1970 * 1_000).rounded(.down)), value >= 0 else {
            throw ClusterEnrollmentError.expired
        }
        return value
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func newSecret() throws -> Data {
        var data = Data(count: 32)
        let status = data.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            guard let base = bytes.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, bytes.count, base)
        }
        guard status == errSecSuccess else { throw ClusterEnrollmentError.randomUnavailable }
        return data
    }

    private func proofInput(_ prover: Prover, _ context: ClusterEnrollmentProofContext) throws -> Data {
        try ControlPlaneCanonicalJSON.encode(ProofInput(invitation: invitation, context: context, prover: prover))
    }

    private struct Transfer: Codable {
        let invitation: ClusterEnrollmentInvitation
        let secret: Data
    }

    private struct ProofInput: Encodable {
        let purpose = "hostwright-cluster-enrollment-v1"
        let invitation: ClusterEnrollmentInvitation
        let context: ClusterEnrollmentProofContext
        let prover: Prover
    }
}

package struct ClusterEnrollmentAddress: Sendable {
    let value: String
    package let host: String
    package let port: UInt16

    package init(_ text: String) throws {
        guard let separator = text.lastIndex(of: ":") else { throw ClusterEnrollmentError.invalidAddress }
        let host = String(text[..<separator]).lowercased()
        let digits = text[text.index(after: separator)...]
        guard digits.wholeMatch(of: /[0-9]{1,5}/) != nil,
              let port = UInt16(digits), port > 0 else {
            throw ClusterEnrollmentError.invalidAddress
        }
        if host.hasPrefix("["), host.hasSuffix("]") {
            let literal = String(host.dropFirst().dropLast())
            var address = in6_addr()
            guard inet_pton(AF_INET6, literal, &address) == 1 else { throw ClusterEnrollmentError.invalidAddress }
            self.host = literal
        } else {
            guard host.utf8.count <= 253,
                  host.wholeMatch(of: /[a-z0-9]([a-z0-9.-]*[a-z0-9])?/) != nil,
                  !host.contains("..") else { throw ClusterEnrollmentError.invalidAddress }
            self.host = host
        }
        self.port = port
        value = "\(host):\(port)"
    }
}
