import CryptoKit
import Foundation
@preconcurrency import Security
import XCTest
import X509

@testable import HostwrightCluster
@testable import HostwrightState

final class ClusterEnrollmentReceiptTLSTests: XCTestCase {
    private let issuedAt: Int64 = 1_800_000_000_000
    private let clusterUUID = UUID()
    private let controlUUID = UUID()
    private let workerUUID = UUID()

    func testReceiptTLSOutlivesIssuanceOnlyWithinRejoinWindow() throws {
        let invitation = makeInvitation()
        let beforeExpiry = date(invitation.expiresAtMilliseconds - 1_000)
        let expiry = date(invitation.expiresAtMilliseconds)
        let deadline = try XCTUnwrap(invitation.rejoinReceiptExpiresAtMilliseconds)
        let ordinary = try workerChain(ClusterEnrollmentTLSIdentity.prepare(for: invitation, now: beforeExpiry))
        XCTAssertNoThrow(try ClusterEnrollmentTLS.verifyWorker(chain: ordinary, invitation: invitation, now: beforeExpiry))
        XCTAssertThrowsError(try ClusterEnrollmentTLSIdentity.prepare(for: invitation, now: expiry)) {
            XCTAssertEqual($0 as? ClusterEnrollmentError, .expired)
        }
        XCTAssertThrowsError(try ClusterEnrollmentTLS.verifyWorker(chain: ordinary, invitation: invitation, now: expiry)) {
            XCTAssertEqual($0 as? ClusterEnrollmentError, .expired)
        }

        let receipt = try ClusterEnrollmentTLSIdentity.prepare(for: invitation, receiptOnly: true, now: expiry)
        let chain = try workerChain(receipt)
        let leaf = try Certificate(derEncoded: Array(try XCTUnwrap(chain.first)))
        XCTAssertEqual(leaf.notValidAfter.timeIntervalSince(leaf.notValidBefore), 90)
        XCTAssertEqual(leaf.notValidBefore, expiry.addingTimeInterval(-5))
        let peer = try ClusterEnrollmentTLS.verifyWorker(chain: chain, invitation: invitation, receiptOnly: true, now: expiry)
        XCTAssertEqual(peer.workerNodeUUID, invitation.workerNodeUUID)
        XCTAssertEqual(peer.certificateSHA256, receipt.certificateSHA256)
        for outsideCertificateValidity in [leaf.notValidBefore.addingTimeInterval(-1), leaf.notValidAfter] {
            XCTAssertThrowsError(try ClusterEnrollmentTLS.verifyWorker(
                chain: chain, invitation: invitation, receiptOnly: true, now: outsideCertificateValidity
            )) { XCTAssertEqual($0 as? ClusterEnrollmentTLSError, .workerCredentialRejected) }
        }

        let nearDeadline = date(deadline - 1_000)
        let late = try ClusterEnrollmentTLSIdentity.prepare(for: invitation, receiptOnly: true, now: nearDeadline)
        let lateChain = try workerChain(late)
        let lateLeaf = try Certificate(derEncoded: Array(try XCTUnwrap(lateChain.first)))
        XCTAssertEqual(lateLeaf.notValidAfter, date(deadline))
        XCTAssertNoThrow(try ClusterEnrollmentTLS.verifyWorker(
            chain: lateChain, invitation: invitation, receiptOnly: true, now: nearDeadline
        ))
        XCTAssertThrowsError(try ClusterEnrollmentTLS.verifyWorker(
            chain: lateChain, invitation: invitation, receiptOnly: true, now: date(deadline)
        )) { XCTAssertEqual($0 as? ClusterEnrollmentError, .expired) }
        XCTAssertThrowsError(try ClusterEnrollmentTLSIdentity.prepare(
            for: makeInvitation(rejoin: nil), receiptOnly: true, now: expiry
        )) { XCTAssertEqual($0 as? ClusterEnrollmentError, .expired) }
    }

    func testReceiptWorkerProfileRejectsAnotherPurposeAndInvitation() throws {
        let invitation = makeInvitation()
        let now = date(issuedAt + 1_000)
        let normalIdentity = try ClusterEnrollmentTLSIdentity.prepare(for: invitation, now: now)
        let receiptIdentity = try ClusterEnrollmentTLSIdentity.prepare(for: invitation, receiptOnly: true, now: now)
        let normalChain = try workerChain(normalIdentity)
        let receiptChain = try workerChain(receiptIdentity)
        let normalURI = "\(ClusterCertificateContract.identityScheme)://\(ClusterCertificateContract.identityHost)"
            + "/enrollment/clusters/\(clusterUUID.uuidString.lowercased())/workers/\(workerUUID.uuidString.lowercased())"
            + "/invitations/\(invitation.tokenID.uuidString.lowercased())"
        let normalLeaf = try Certificate(derEncoded: Array(try XCTUnwrap(normalChain.first)))
        let receiptLeaf = try Certificate(derEncoded: Array(try XCTUnwrap(receiptChain.first)))
        XCTAssertEqual(Array(try XCTUnwrap(normalLeaf.extensions.subjectAlternativeNames)), [.uniformResourceIdentifier(normalURI)])
        XCTAssertEqual(Array(try XCTUnwrap(receiptLeaf.extensions.subjectAlternativeNames)), [
            .uniformResourceIdentifier(normalURI + "/receipt-recovery"),
        ])
        XCTAssertEqual(try QUICEnrollmentTLS(invitation: invitation, identity: .worker(normalIdentity))
            .profile(at: now).applicationProtocols, ["hostwright-cluster-enrollment/2", ClusterEnrollmentTLS.applicationProtocol])
        XCTAssertEqual(try QUICEnrollmentTLS(invitation: invitation, identity: .worker(receiptIdentity), receiptOnly: true)
            .profile(at: now).applicationProtocols, ["hostwright-cluster-enrollment-receipt/2", "hostwright-cluster-enrollment-receipt/1"])
        XCTAssertThrowsError(try ClusterEnrollmentTLS.verifyWorker(
            chain: normalChain, invitation: invitation, receiptOnly: true, now: now
        )) { XCTAssertEqual($0 as? ClusterEnrollmentTLSError, .workerCredentialRejected) }
        XCTAssertThrowsError(try ClusterEnrollmentTLS.verifyWorker(chain: receiptChain, invitation: invitation, now: now)) {
            XCTAssertEqual($0 as? ClusterEnrollmentTLSError, .workerCredentialRejected)
        }
        XCTAssertThrowsError(try ClusterEnrollmentTLS.verifyWorker(
            chain: receiptChain, invitation: makeInvitation(), receiptOnly: true, now: now
        )) { XCTAssertEqual($0 as? ClusterEnrollmentTLSError, .workerCredentialRejected) }
    }

    func testReceiptTLSStillRequiresPinnedCurrentControlLeaf() throws {
        let expiry = date(issuedAt + ClusterEnrollmentInvitation.lifetimeMilliseconds)
        let chain = try controlChain(validFrom: expiry)
        let invitation = makeInvitation(authoritySHA256: ClusterEnrollmentToken.digest(try XCTUnwrap(chain.last)))
        let now = expiry.addingTimeInterval(1)
        let peer = try ClusterEnrollmentTLS.verifyControl(chain: chain, invitation: invitation, receiptOnly: true, now: now)
        XCTAssertEqual(peer.identity.nodeID, ClusterNodeID(uuid: controlUUID))
        XCTAssertThrowsError(try ClusterEnrollmentTLS.verifyControl(
            chain: chain, invitation: makeInvitation(), receiptOnly: true, now: now
        )) { XCTAssertEqual($0 as? ClusterCertificateError, .certificateTrustRejected) }
        XCTAssertThrowsError(try ClusterEnrollmentTLS.verifyControl(
            chain: chain, invitation: invitation, receiptOnly: true, now: expiry.addingTimeInterval(61)
        )) { XCTAssertEqual($0 as? ClusterCertificateError, .certificateExpired) }
    }

    private func makeInvitation(
        rejoin: Bool? = true, authoritySHA256: String = String(repeating: "a", count: 64)
    ) -> ClusterEnrollmentInvitation {
        .init(
            tokenID: UUID(), clusterUUID: clusterUUID, controlNodeUUID: controlUUID, workerNodeUUID: workerUUID,
            nodeName: "worker", nodeAddress: "127.0.0.1:8443", authoritySHA256: authoritySHA256, authorityGeneration: 1,
            issuedAtMilliseconds: issuedAt, expiresAtMilliseconds: issuedAt + ClusterEnrollmentInvitation.lifetimeMilliseconds,
            rejoin: rejoin
        )
    }

    private func date(_ milliseconds: Int64) -> Date { Date(timeIntervalSince1970: Double(milliseconds) / 1_000) }

    private func workerChain(_ identity: ClusterEnrollmentTLSIdentity) throws -> [Data] {
        var certificate: SecCertificate?
        XCTAssertEqual(SecIdentityCopyCertificate(identity.securityIdentity, &certificate), errSecSuccess)
        return [SecCertificateCopyData(try XCTUnwrap(certificate)) as Data]
    }

    private func controlChain(validFrom: Date) throws -> [Data] {
        let caKey = Certificate.PrivateKey(P256.Signing.PrivateKey())
        let caName = try DistinguishedName { CommonName("Hostwright Receipt Test CA") }
        let cluster = ClusterID(uuid: clusterUUID)
        let generation = try ClusterCertificateGeneration(1)
        let ca = try Certificate(
            version: .v3, serialNumber: .init(), publicKey: caKey.publicKey,
            notValidBefore: validFrom.addingTimeInterval(-60), notValidAfter: validFrom.addingTimeInterval(600),
            issuer: caName, subject: caName, signatureAlgorithm: .ecdsaWithSHA256,
            extensions: Certificate.Extensions {
                Critical(BasicConstraints.isCertificateAuthority(maxPathLength: 0))
                Critical(KeyUsage(keyCertSign: true, cRLSign: true))
                SubjectAlternativeNames([.uniformResourceIdentifier(ClusterCertificateAuthority.identityURI(
                    clusterID: cluster, generation: generation
                ))])
                SubjectKeyIdentifier(hash: caKey.publicKey)
            }, issuerPrivateKey: caKey
        )
        let key = Certificate.PrivateKey(P256.Signing.PrivateKey())
        let identity = try ClusterCertificateIdentity(
            clusterID: cluster, nodeID: ClusterNodeID(uuid: controlUUID), role: .nodeAgentClient, generation: generation
        )
        let subject = try DistinguishedName { CommonName("Hostwright Receipt Test Control") }
        let authorityKeyIdentifier = try XCTUnwrap(ca.extensions.subjectKeyIdentifier?.keyIdentifier)
        let leaf = try Certificate(
            version: .v3, serialNumber: .init(), publicKey: key.publicKey,
            notValidBefore: validFrom, notValidAfter: validFrom.addingTimeInterval(60),
            issuer: caName, subject: subject, signatureAlgorithm: .ecdsaWithSHA256,
            extensions: Certificate.Extensions {
                Critical(BasicConstraints.notCertificateAuthority)
                Critical(KeyUsage(digitalSignature: true))
                try ExtendedKeyUsage([.clientAuth])
                SubjectAlternativeNames([.uniformResourceIdentifier(identity.uri)])
                SubjectKeyIdentifier(hash: key.publicKey)
                AuthorityKeyIdentifier(keyIdentifier: authorityKeyIdentifier)
            }, issuerPrivateKey: caKey
        )
        return try [leaf, ca].map { try Data($0.serializeAsPEM().derBytes) }
    }
}
