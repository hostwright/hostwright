import CryptoKit
import Foundation
import HostwrightState
@preconcurrency import Security
import X509

package enum ClusterEnrollmentTLSError: Error, Equatable, Sendable {
    case identityUnavailable
    case unexpectedCertificateChain
    case workerCredentialRejected
}

package struct ClusterEnrollmentTLSIdentity: @unchecked Sendable {
    package let securityIdentity: SecIdentity
    package let certificateSHA256: String

    package static func prepare(
        for invitation: ClusterEnrollmentInvitation, receiptOnly: Bool = false, now: Date = Date()
    ) throws -> Self {
        let window = try ClusterEnrollmentTLS.requireCurrent(invitation, receiptOnly: receiptOnly, now: now)
        let invitationValidity = ClusterEnrollmentTLS.validity(of: invitation, expiresAtMilliseconds: window.expiresAtMilliseconds)
        let validity = receiptOnly ? ClusterEnrollmentTLS.receiptValidity(within: invitationValidity, at: now) : invitationValidity
        guard validity.contains(now), now < validity.upperBound else { throw ClusterEnrollmentError.expired }

        let key = try makeNonexportableKey()
        let signingKey = try Certificate.PrivateKey(key)
        let subject = try ClusterEnrollmentTLS.workerSubject()
        let identityURI = ClusterEnrollmentTLS.workerURI(invitation, receiptOnly: receiptOnly)
        let certificate = try Certificate(
            version: .v3, serialNumber: .init(), publicKey: signingKey.publicKey,
            notValidBefore: validity.lowerBound, notValidAfter: validity.upperBound,
            issuer: subject, subject: subject, signatureAlgorithm: .ecdsaWithSHA256,
            extensions: Certificate.Extensions {
                Critical(BasicConstraints.notCertificateAuthority)
                Critical(KeyUsage(digitalSignature: true))
                try ExtendedKeyUsage([.serverAuth])
                SubjectAlternativeNames([.uniformResourceIdentifier(identityURI)])
            },
            issuerPrivateKey: signingKey
        )
        let der = try Data(certificate.serializeAsPEM().derBytes)
        guard let securityCertificate = SecCertificateCreateWithData(nil, der as CFData),
              let identity = SecIdentityCreate(nil, securityCertificate, key) else {
            throw ClusterEnrollmentTLSError.identityUnavailable
        }
        return Self(securityIdentity: identity, certificateSHA256: ClusterEnrollmentToken.digest(der))
    }

    private static func makeNonexportableKey() throws -> SecKey {
        let privateAttributes: [CFString: Any] = [
            kSecAttrIsPermanent: false,
            kSecAttrIsSensitive: true,
            kSecAttrIsExtractable: false,
        ]
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits: 256,
            kSecAttrIsSensitive: true,
            kSecAttrIsExtractable: false,
            kSecPrivateKeyAttrs: privateAttributes,
        ]
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, nil),
              let actual = SecKeyCopyAttributes(key) as NSDictionary?,
              (actual[kSecAttrIsPermanent] as? NSNumber)?.boolValue == false,
              (actual[kSecAttrIsExtractable] as? NSNumber)?.boolValue == false else {
            throw ClusterEnrollmentTLSError.identityUnavailable
        }
        return key
    }
}

/// This observation only scopes the TLS connection that carries the enrollment proof.
package struct ClusterEnrollmentTransientWorkerPeer: Equatable, Sendable {
    package let workerNodeUUID: UUID
    package let certificateSHA256: String

    fileprivate init(workerNodeUUID: UUID, certificateSHA256: String) {
        self.workerNodeUUID = workerNodeUUID
        self.certificateSHA256 = certificateSHA256
    }
}

package enum ClusterEnrollmentTLS {
    package static let applicationProtocol = "hostwright-cluster-enrollment/1"
    private static let maximumWorkerCertificateBytes = 4 * 1_024
    private static let receiptCertificateLifetime: TimeInterval = 90
    private static let receiptClockSkew: TimeInterval = 5

    package static func verifyControl(
        chain: [Data], invitation: ClusterEnrollmentInvitation, receiptOnly: Bool = false, now: Date = Date()
    ) throws -> ClusterCertificatePeer {
        let window = try requireCurrent(invitation, receiptOnly: receiptOnly, now: now)
        guard chain.count == 2 else { throw ClusterEnrollmentTLSError.unexpectedCertificateChain }
        let verifier = try pinnedVerifier(invitation: invitation, authorityDER: chain[1])
        let trust = verifier.trustBundle
        return try verifier.verify(
            peerCertificateDER: chain[0],
            expectedIdentity: ClusterCertificateIdentity(
                clusterID: trust.clusterID, nodeID: ClusterNodeID(uuid: invitation.controlNodeUUID),
                role: .nodeAgentClient, generation: trust.activeGeneration
            ),
            nowMilliseconds: window.timestamp
        )
    }

    static func pinnedVerifier(
        invitation: ClusterEnrollmentInvitation, authorityDER: Data
    ) throws -> ClusterMutualTLSVerifier {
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

    package static func verifyWorker(
        chain: [Data], invitation: ClusterEnrollmentInvitation, receiptOnly: Bool = false, now: Date = Date()
    ) throws -> ClusterEnrollmentTransientWorkerPeer {
        let window = try requireCurrent(invitation, receiptOnly: receiptOnly, now: now)
        guard chain.count == 1, let der = chain.first, (1...maximumWorkerCertificateBytes).contains(der.count) else {
            throw ClusterEnrollmentTLSError.unexpectedCertificateChain
        }
        let validity = validity(of: invitation, expiresAtMilliseconds: window.expiresAtMilliseconds)
        let subject = try workerSubject()
        guard let certificate = try? Certificate(derEncoded: Array(der)),
              certificate.version == .v3, certificate.signatureAlgorithm == .ecdsaWithSHA256,
              certificate.subject == subject, certificate.issuer == subject,
              matchesWorkerValidity(certificate, within: validity, receiptOnly: receiptOnly, at: now),
              certificate.extensions.count == 4,
              try certificate.extensions.basicConstraints == .notCertificateAuthority,
              try certificate.extensions.keyUsage == KeyUsage(digitalSignature: true),
              let extendedKeyUsage = try certificate.extensions.extendedKeyUsage,
              Array(extendedKeyUsage) == [.serverAuth],
              let names = try certificate.extensions.subjectAlternativeNames,
              Array(names) == [.uniformResourceIdentifier(workerURI(invitation, receiptOnly: receiptOnly))],
              P256.Signing.PublicKey(certificate.publicKey) != nil,
              certificate.publicKey.isValidSignature(certificate.signature, for: certificate) else {
            throw ClusterEnrollmentTLSError.workerCredentialRejected
        }
        return ClusterEnrollmentTransientWorkerPeer(
            workerNodeUUID: invitation.workerNodeUUID, certificateSHA256: ClusterEnrollmentToken.digest(der)
        )
    }

    fileprivate static func requireCurrent(
        _ invitation: ClusterEnrollmentInvitation, receiptOnly: Bool, now: Date
    ) throws -> (timestamp: UInt64, expiresAtMilliseconds: Int64) {
        guard invitation.workerNodeUUID != invitation.controlNodeUUID, invitation.authorityGeneration > 0,
              invitation.authoritySHA256.wholeMatch(of: /[a-f0-9]{64}/) != nil else {
            throw ClusterEnrollmentError.invalidToken
        }
        let timestamp = try ClusterEnrollmentToken.milliseconds(now)
        if receiptOnly {
            guard invitation.allowsRejoinReceipt(at: timestamp), let expires = invitation.rejoinReceiptExpiresAtMilliseconds else {
                throw ClusterEnrollmentError.expired
            }
            return (UInt64(timestamp), expires)
        }
        guard invitation.isCurrent(at: timestamp) else { throw ClusterEnrollmentError.expired }
        return (UInt64(timestamp), invitation.expiresAtMilliseconds)
    }

    fileprivate static func validity(
        of invitation: ClusterEnrollmentInvitation, expiresAtMilliseconds expires: Int64
    ) -> ClosedRange<Date> {
        let start = Date(timeIntervalSince1970: TimeInterval(invitation.issuedAtMilliseconds / 1_000))
        // X.509 uses whole seconds. The TLS verifier still enforces the invitation's exact deadline.
        let end = Date(timeIntervalSince1970: TimeInterval(expires / 1_000 + (expires % 1_000 == 0 ? 0 : 1)))
        return start...end
    }

    fileprivate static func receiptValidity(within window: ClosedRange<Date>, at now: Date) -> ClosedRange<Date> {
        let backdated = Date(timeIntervalSince1970: now.timeIntervalSince1970.rounded(.down) - receiptClockSkew)
        let start = max(window.lowerBound, backdated)
        return start...receiptCertificateExpiry(start: start, deadline: window.upperBound)
    }

    private static func receiptCertificateExpiry(start: Date, deadline: Date) -> Date {
        min(start.addingTimeInterval(receiptCertificateLifetime), deadline)
    }

    private static func matchesWorkerValidity(
        _ certificate: Certificate, within window: ClosedRange<Date>, receiptOnly: Bool, at now: Date
    ) -> Bool {
        let start = certificate.notValidBefore
        let end = certificate.notValidAfter
        guard start <= now, now < end else { return false }
        if receiptOnly {
            return start >= window.lowerBound && end == receiptCertificateExpiry(start: start, deadline: window.upperBound)
        }
        return start == window.lowerBound && end == window.upperBound
    }

    fileprivate static func workerSubject() throws -> DistinguishedName {
        try DistinguishedName {
            OrganizationName("Hostwright")
            CommonName("Hostwright Cluster Enrollment")
        }
    }

    fileprivate static func workerURI(_ invitation: ClusterEnrollmentInvitation, receiptOnly: Bool) -> String {
        "\(ClusterCertificateContract.identityScheme)://\(ClusterCertificateContract.identityHost)"
            + "/enrollment/clusters/\(invitation.clusterUUID.uuidString.lowercased())"
            + "/workers/\(invitation.workerNodeUUID.uuidString.lowercased())"
            + "/invitations/\(invitation.tokenID.uuidString.lowercased())"
            + (receiptOnly ? "/receipt-recovery" : "")
    }
}
