import Foundation
@preconcurrency import Security
import XCTest
import X509

@testable import HostwrightCluster
import HostwrightControlPlane

struct RotationLoopbackCA {
    struct Leaf {
        let handle: ClusterCertificateIdentityHandle
        let key: Certificate.PrivateKey
        let expiry: Date
    }

    let cluster: ClusterID
    let generation: ClusterCertificateGeneration
    let authority: ClusterCertificateAuthority
    let certificate: Certificate
    let key: Certificate.PrivateKey

    init(cluster: ClusterID, generation: ClusterCertificateGeneration, now: Date) throws {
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
        self.authority = try .init(
            clusterID: cluster, generation: generation, certificateDER: Data(certificate.serializeAsPEM().derBytes)
        )
    }

    func leaf(node: ClusterNodeID, role: ClusterCertificateRole, lifetime: TimeInterval, now: Date) throws -> Leaf {
        let privateKey = try Self.inMemoryKey()
        let leafKey = try Certificate.PrivateKey(privateKey)
        let identity = try ClusterCertificateIdentity(clusterID: cluster, nodeID: node, role: role, generation: generation)
        let authorityKeyIdentifier = try XCTUnwrap(certificate.extensions.subjectKeyIdentifier?.keyIdentifier)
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
        let securityCertificate = try XCTUnwrap(SecCertificateCreateWithData(nil, der as CFData))
        let signingIdentity = try XCTUnwrap(SecIdentityCreate(nil, securityCertificate, privateKey))
        let certificateAuthority = try XCTUnwrap(SecCertificateCreateWithData(nil, authority.certificateDER as CFData))
        // Transport validates the DER and SecIdentity, and does not resolve these opaque fields.
        let references = try ClusterCertificateOwnedReferences(
            keyPersistentReference: Data([1]), certificatePersistentReference: Data([2])
        )
        let credential = try ClusterCertificateLeafCredential(identity: identity, certificateDER: der, references: references)
        return Leaf(
            handle: ClusterCertificateIdentityHandle(identity: signingIdentity, certificateChain: [certificateAuthority], credential: credential),
            key: leafKey, expiry: try Certificate(derEncoded: Array(der)).notValidAfter
        )
    }

    private static func inMemoryKey() throws -> SecKey {
        let properties: [CFString: Any] = [kSecAttrIsPermanent: false, kSecAttrIsSensitive: true, kSecAttrIsExtractable: false]
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: 256,
            kSecAttrIsSensitive: true, kSecAttrIsExtractable: false, kSecPrivateKeyAttrs: properties
        ]
        let key = try XCTUnwrap(SecKeyCreateRandomKey(attributes as CFDictionary, nil))
        let actual = try XCTUnwrap(SecKeyCopyAttributes(key) as NSDictionary?)
        XCTAssertEqual((actual[kSecAttrIsPermanent] as? NSNumber)?.boolValue, false)
        XCTAssertEqual((actual[kSecAttrIsExtractable] as? NSNumber)?.boolValue, false)
        return key
    }
}
