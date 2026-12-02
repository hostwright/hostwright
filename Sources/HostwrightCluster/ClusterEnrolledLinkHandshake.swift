import Foundation
import HostwrightControlPlane
import Security

package enum ClusterEnrolledLinkError: Error, Equatable, Sendable {
    case unauthorizedPeer, invalidHandshake, invalidClock
}

package enum ClusterEnrolledLinkHandshake {
    private static let enrolled = Data([1])
    private static let heartbeat = UInt8(2)
    private static let heartbeatOpeningBytes = 9
    private static let challengeLimit = 1_024

    package static func acceptWorker(
        on link: ClusterQUICLink, authority: ClusterSessionAuthority, timeout: Duration
    ) async throws -> ClusterLinkWorkerSession {
        try await accept(on: link, openingLimit: enrolled.count, timeout: timeout) { opening in
            guard opening == enrolled else { throw ClusterEnrolledLinkError.invalidHandshake }
            return authority
        }
    }

    package static func acceptHeartbeat(
        on link: ClusterQUICLink, timeout: Duration,
        authorityForEpoch: @escaping @Sendable (ClusterMembershipEpoch) throws -> ClusterSessionAuthority
    ) async throws -> ClusterLinkWorkerSession {
        try await accept(on: link, openingLimit: heartbeatOpeningBytes, timeout: timeout) { opening in
            guard opening.count == heartbeatOpeningBytes, opening.first == heartbeat else {
                throw ClusterEnrolledLinkError.invalidHandshake
            }
            let epoch = opening.dropFirst().reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            guard epoch > 0 else { throw ClusterEnrolledLinkError.invalidHandshake }
            return try authorityForEpoch(ClusterMembershipEpoch(epoch))
        }
    }

    private static func accept(
        on link: ClusterQUICLink, openingLimit: Int, timeout: Duration,
        authority: @escaping @Sendable (Data) throws -> ClusterSessionAuthority
    ) async throws -> ClusterLinkWorkerSession {
        do {
            return try await withQUICTimeout(timeout) {
                var streams = link.inboundStreams.makeAsyncIterator()
                guard let handshake = await streams.next() else { throw ClusterEnrolledLinkError.invalidHandshake }
                defer { handshake.cancel() }
                guard let opening = try await handshake.receiveFrame(maximumPayloadBytes: openingLimit) else {
                    throw ClusterEnrolledLinkError.invalidHandshake
                }
                let session = try ClusterLinkWorkerSession(
                    authenticatedPeer: link.authenticatedPeer, authority: authority(opening)
                )
                do {
                    let challenge = try await session.issueChallenge(nowMilliseconds: milliseconds())
                    try await handshake.sendFrame(challenge, maximumPayloadBytes: challengeLimit)
                    guard let proof = try await handshake.receiveFrame(maximumPayloadBytes: ClusterLinkWorkerSession.maximumProofBytes),
                          try await handshake.receiveFrame(maximumPayloadBytes: 1) == nil else {
                        throw ClusterEnrolledLinkError.invalidHandshake
                    }
                    _ = try await session.acceptProof(proof, nowMilliseconds: milliseconds())
                    try await handshake.sendFrame(enrolled, maximumPayloadBytes: 1)
                    try await handshake.finishSending()
                    return session
                } catch {
                    try? await session.close()
                    throw error
                }
            }
        } catch {
            link.cancel()
            throw error
        }
    }

    package static func authenticateControl(
        on link: ClusterQUICLink, identity: ClusterNodeAgentTransportIdentity,
        membershipEpoch: ClusterMembershipEpoch, timeout: Duration
    ) async throws {
        try await authenticate(
            on: link, identity: identity, membershipEpoch: membershipEpoch, opening: enrolled, timeout: timeout
        )
    }

    package static func authenticateHeartbeat(
        on link: ClusterQUICLink, identity: ClusterNodeAgentTransportIdentity,
        membershipEpoch: ClusterMembershipEpoch, timeout: Duration
    ) async throws {
        guard membershipEpoch.value > 0 else { throw ClusterEnrolledLinkError.invalidHandshake }
        var opening = Data([heartbeat])
        withUnsafeBytes(of: membershipEpoch.value.bigEndian) { opening.append(contentsOf: $0) }
        try await authenticate(
            on: link, identity: identity, membershipEpoch: membershipEpoch, opening: opening, timeout: timeout
        )
    }

    private static func authenticate(
        on link: ClusterQUICLink, identity: ClusterNodeAgentTransportIdentity,
        membershipEpoch: ClusterMembershipEpoch, opening: Data, timeout: Duration
    ) async throws {
        do {
            try await withQUICTimeout(timeout) {
                let certificate = identity.certificateIdentity
                guard certificate.role == .nodeAgentClient, case .server(let worker) = link.authenticatedPeer,
                      worker.identity.clusterID == certificate.clusterID else {
                    throw ClusterEnrolledLinkError.unauthorizedPeer
                }
                let handshake = try await link.openStream()
                defer { handshake.cancel() }
                try await handshake.sendFrame(opening, maximumPayloadBytes: opening.count)
                guard let challenge = try await handshake.receiveFrame(maximumPayloadBytes: challengeLimit) else {
                    throw ClusterEnrolledLinkError.invalidHandshake
                }
                let proof = try makeProof(challenge, identity: identity, membershipEpoch: membershipEpoch)
                try await handshake.sendFrame(proof, maximumPayloadBytes: ClusterLinkWorkerSession.maximumProofBytes)
                try await handshake.finishSending()
                guard try await handshake.receiveFrame(maximumPayloadBytes: 1) == enrolled,
                      try await handshake.receiveFrame(maximumPayloadBytes: 1) == nil else {
                    throw ClusterEnrolledLinkError.invalidHandshake
                }
            }
        } catch {
            link.cancel()
            throw error
        }
    }

    private static func makeProof(
        _ bytes: Data, identity: ClusterNodeAgentTransportIdentity, membershipEpoch: ClusterMembershipEpoch
    ) throws -> Data {
        let challenge = try ClusterSessionWireContract.decodeChallenge(bytes)
        let certificate = identity.certificateIdentity
        let credential = ClusterSessionCredential.x509CredentialID(leafCertificateSHA256: identity.certificateSHA256)
        let now = try milliseconds()
        guard challenge.clusterID == certificate.clusterID, challenge.nodeID == certificate.nodeID,
              challenge.subjectID == ClusterSessionCredential.x509SubjectID(identity: certificate),
              challenge.credentialID == credential, challenge.membershipEpoch == membershipEpoch,
              challenge.issuedAtMilliseconds <= now + 2_000, now < challenge.expiresAtMilliseconds,
              challenge.expiresAtMilliseconds - challenge.issuedAtMilliseconds <= ClusterSessionContract.maximumChallengeLifetimeMilliseconds,
              bytes == (try challenge.canonicalData()) else {
            throw ClusterEnrolledLinkError.unauthorizedPeer
        }
        var key: SecKey?
        guard SecIdentityCopyPrivateKey(identity.securityIdentity, &key) == errSecSuccess, let key,
              let signature = SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, bytes as CFData, nil) else {
            throw ClusterEnrolledLinkError.unauthorizedPeer
        }
        let proof = try ClusterSessionProof(credentialID: credential, signatureDERBase64: (signature as Data).base64EncodedString())
        return try ControlPlaneCanonicalJSON.encode(proof)
    }

    package static func milliseconds() throws -> UInt64 {
        guard let value = UInt64(exactly: (Date().timeIntervalSince1970 * 1_000).rounded(.down)), value <= UInt64(Int64.max) else {
            throw ClusterEnrolledLinkError.invalidClock
        }
        return value
    }
}
