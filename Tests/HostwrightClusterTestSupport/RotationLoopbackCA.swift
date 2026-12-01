import Foundation
@preconcurrency import Security
import X509

import HostwrightCluster
import HostwrightControlPlane

package struct RotationLoopbackCA {
    package typealias MakeIdentityHandle = (SecIdentity, [SecCertificate], ClusterCertificateLeafCredential) -> ClusterCertificateIdentityHandle

    private enum FixtureError: Error { case ephemeralKey, certificateIdentity }

    package struct Leaf {
        package let handle: ClusterCertificateIdentityHandle
        package let key: Certificate.PrivateKey
        package let expiry: Date
    }

    package let cluster: ClusterID
    package let generation: ClusterCertificateGeneration
    package let authority: ClusterCertificateAuthority
    package let certificate: Certificate
    package let key: Certificate.PrivateKey
    private let makeIdentityHandle: MakeIdentityHandle

    package init(
        cluster: ClusterID, generation: ClusterCertificateGeneration, now: Date,
        makeIdentityHandle: @escaping MakeIdentityHandle
    ) throws {
        let key = try Certificate.PrivateKey(Self.inMemoryKey())
        let name = try DistinguishedName { CommonName("Hostwright Loopback CA") }
        let certificate = try Certificate(
            version: .v3, serialNumber: .init(), publicKey: key.publicKey,
            notValidBefore: now.addingTimeInterval(-60), notValidAfter: now.addingTimeInterval(8 * 86_400),
            issuer: name, subject: name, signatureAlgorithm: .ecdsaWithSHA256,
            extensions: Certificate.Extensions {
                Critical(BasicConstraints.isCertificateAuthority(maxPathLength: 0))
                Critical(KeyUsage(keyCertSign: true, cRLSign: true))
                SubjectAlternativeNames([.uniformResourceIdentifier(ClusterCertificateAuthority.identityURI(
                    clusterID: cluster, generation: generation
                ))])
                SubjectKeyIdentifier(hash: key.publicKey)
            }, issuerPrivateKey: key
        )
        self.cluster = cluster
        self.generation = generation
        self.key = key
        self.certificate = certificate
        self.makeIdentityHandle = makeIdentityHandle
        self.authority = try .init(
            clusterID: cluster, generation: generation, certificateDER: Data(certificate.serializeAsPEM().derBytes)
        )
    }

    package func leaf(node: ClusterNodeID, role: ClusterCertificateRole, lifetime: TimeInterval, now: Date) throws -> Leaf {
        let privateKey = try Self.inMemoryKey()
        let leafKey = try Certificate.PrivateKey(privateKey)
        let identity = try ClusterCertificateIdentity(clusterID: cluster, nodeID: node, role: role, generation: generation)
        guard let authorityKeyIdentifier = try certificate.extensions.subjectKeyIdentifier?.keyIdentifier else {
            throw FixtureError.certificateIdentity
        }
        let subject = try DistinguishedName { CommonName("Hostwright Loopback \(role.rawValue)") }
        let certificate = try Certificate(
            version: .v3, serialNumber: .init(), publicKey: leafKey.publicKey,
            notValidBefore: now.addingTimeInterval(-30), notValidAfter: now.addingTimeInterval(lifetime),
            issuer: self.certificate.subject, subject: subject, signatureAlgorithm: .ecdsaWithSHA256,
            extensions: Certificate.Extensions {
                Critical(BasicConstraints.notCertificateAuthority)
                Critical(KeyUsage(digitalSignature: true))
                try ExtendedKeyUsage(role == .nodeAgentServer ? [.serverAuth] : [.clientAuth])
                SubjectAlternativeNames([.uniformResourceIdentifier(identity.uri)])
                SubjectKeyIdentifier(hash: leafKey.publicKey)
                AuthorityKeyIdentifier(keyIdentifier: authorityKeyIdentifier)
            }, issuerPrivateKey: key
        )
        let der = try Data(certificate.serializeAsPEM().derBytes)
        guard let securityCertificate = SecCertificateCreateWithData(nil, der as CFData),
              let signingIdentity = SecIdentityCreate(nil, securityCertificate, privateKey),
              let certificateAuthority = SecCertificateCreateWithData(nil, authority.certificateDER as CFData) else {
            throw FixtureError.certificateIdentity
        }
        // Transport validates the DER and SecIdentity, and does not resolve these opaque fields.
        let references = try ClusterCertificateOwnedReferences(
            keyPersistentReference: Data([1]), certificatePersistentReference: Data([2])
        )
        let credential = try ClusterCertificateLeafCredential(identity: identity, certificateDER: der, references: references)
        return Leaf(
            handle: makeIdentityHandle(signingIdentity, [certificateAuthority], credential),
            key: leafKey, expiry: try Certificate(derEncoded: Array(der)).notValidAfter
        )
    }

    private static func inMemoryKey() throws -> SecKey {
        let properties: [CFString: Any] = [kSecAttrIsPermanent: false, kSecAttrIsSensitive: true, kSecAttrIsExtractable: false]
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: 256,
            kSecAttrIsSensitive: true, kSecAttrIsExtractable: false, kSecPrivateKeyAttrs: properties
        ]
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, nil),
              let actual = SecKeyCopyAttributes(key) as NSDictionary?,
              (actual[kSecAttrIsPermanent] as? NSNumber)?.boolValue == false,
              (actual[kSecAttrIsExtractable] as? NSNumber)?.boolValue == false else {
            throw FixtureError.ephemeralKey
        }
        return key
    }
}
