import Foundation
import HostwrightControlPlane
import Security

package enum ClusterEnrolledLinkError: Error, Equatable, Sendable {
    case unauthorizedPeer, invalidHandshake, invalidClock
}

package enum ClusterEnrolledLinkHandshake {
    private static let enrolled = Data([1])
    enum Purpose: UInt8, Sendable {
        case heartbeat = 2
        case removal = 3
        case rotation = 4
        case restoreInventory = 5
    }

    private static let sessionOpeningBytes = 9
    static let challengeLimit = 1_024

    package static func acceptWorker(
        on link: ClusterQUICLink, authority: ClusterSessionAuthority, timeout: Duration
    ) async throws -> ClusterLinkWorkerSession {
        let (session, _) = try await accept(on: link, openingLimit: enrolled.count, timeout: timeout) { opening in
            guard opening == enrolled else { throw ClusterEnrolledLinkError.invalidHandshake }
            return (authority, ())
        }
        return session
    }

    static func acceptEnrolledSession(
        on link: ClusterQUICLink, timeout: Duration,
        authorityForEpoch: @escaping @Sendable (ClusterMembershipEpoch) throws -> ClusterSessionAuthority,
        restoreInventoryAuthority: (@Sendable (ClusterMembershipEpoch) throws -> ClusterSessionAuthority)? = nil,
        authorizePurpose: @escaping @Sendable (Purpose) throws -> Void
    ) async throws -> (ClusterLinkWorkerSession, Purpose) {
        try await accept(on: link, openingLimit: sessionOpeningBytes, timeout: timeout) { opening in
            let (epoch, purpose) = try decodeOpening(opening, authorizePurpose: authorizePurpose)
            if purpose == .restoreInventory {
                guard let restoreInventoryAuthority else { throw ClusterEnrolledLinkError.unauthorizedPeer }
                return (try restoreInventoryAuthority(epoch), purpose)
            }
            return (try authorityForEpoch(epoch), purpose)
        }
    }

    static func decodeOpening(
        _ opening: Data, authorizePurpose: (Purpose) throws -> Void
    ) throws -> (ClusterMembershipEpoch, Purpose) {
        guard opening.count == sessionOpeningBytes, let marker = opening.first, let purpose = Purpose(rawValue: marker) else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        try authorizePurpose(purpose)
        let epoch = opening.dropFirst().reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        guard epoch > 0 else { throw ClusterEnrolledLinkError.invalidHandshake }
        return (ClusterMembershipEpoch(epoch), purpose)
    }

    private static func accept<Context: Sendable>(
        on link: ClusterQUICLink, openingLimit: Int, timeout: Duration,
        authority: @escaping @Sendable (Data) throws -> (ClusterSessionAuthority, Context)
    ) async throws -> (ClusterLinkWorkerSession, Context) {
        do {
            return try await withQUICTimeout(timeout) {
                var streams = link.inboundStreams.makeAsyncIterator()
                guard let handshake = await streams.next() else { throw ClusterEnrolledLinkError.invalidHandshake }
                defer { handshake.cancel() }
                let traced = link.tracesHandshake
                let openingFrameLimit = ClusterHandshakeFrame.frameLimit(openingLimit, traced: traced)
                guard let frame = try await handshake.receiveFrame(maximumPayloadBytes: openingFrameLimit) else {
                    throw ClusterEnrolledLinkError.invalidHandshake
                }
                let tracedOpening = try traced ? ClusterHandshakeFrame.decodeTraced(frame) : nil
                let operation = tracedOpening?.operation
                let (authorized, context) = try authority(tracedOpening?.payload ?? frame)
                let session = try ClusterLinkWorkerSession(authenticatedPeer: link.authenticatedPeer, authority: authorized)
                do {
                    let challenge = try await session.issueChallenge(nowMilliseconds: milliseconds(), operationUUID: operation)
                    try await ClusterHandshakeFrame.send(challenge, operation: operation, to: handshake, limit: challengeLimit)
                    guard let proof = try await ClusterHandshakeFrame.receive(from: handshake, operation: operation,
                                  limit: ClusterLinkWorkerSession.maximumProofBytes),
                          try await handshake.receiveFrame(maximumPayloadBytes: 1) == nil else {
                        throw ClusterEnrolledLinkError.invalidHandshake
                    }
                    _ = try await session.acceptProof(proof, nowMilliseconds: milliseconds())
                    try await ClusterHandshakeFrame.send(enrolled, operation: operation, to: handshake, limit: 1)
                    try await handshake.finishSending()
                    return (session, context)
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
        _ = try await authenticate(
            on: link, identity: identity, membershipEpoch: membershipEpoch, opening: enrolled, timeout: timeout
        )
    }

    static func authenticateEnrolledSession(
        on link: ClusterQUICLink, identity: ClusterNodeAgentTransportIdentity,
        membershipEpoch: ClusterMembershipEpoch, purpose: Purpose, timeout: Duration
    ) async throws -> UUID {
        guard membershipEpoch.value > 0 else { throw ClusterEnrolledLinkError.invalidHandshake }
        var opening = Data([purpose.rawValue])
        withUnsafeBytes(of: membershipEpoch.value.bigEndian) { opening.append(contentsOf: $0) }
        return try await authenticate(
            on: link, identity: identity, membershipEpoch: membershipEpoch, opening: opening, timeout: timeout
        )
    }

    private static func authenticate(
        on link: ClusterQUICLink, identity: ClusterNodeAgentTransportIdentity,
        membershipEpoch: ClusterMembershipEpoch, opening: Data, timeout: Duration
    ) async throws -> UUID {
        do {
            return try await withQUICTimeout(timeout) {
                let certificate = identity.certificateIdentity
                guard certificate.role == .nodeAgentClient, case .server(let worker) = link.authenticatedPeer,
                      worker.identity.clusterID == certificate.clusterID else {
                    throw ClusterEnrolledLinkError.unauthorizedPeer
                }
                let handshake = try await link.openStream()
                defer { handshake.cancel() }
                let operation = link.tracesHandshake ? UUID() : nil
                try await ClusterHandshakeFrame.send(opening, operation: operation, to: handshake, limit: opening.count)
                guard let challenge = try await ClusterHandshakeFrame.receive(from: handshake, operation: operation, limit: challengeLimit) else {
                    throw ClusterEnrolledLinkError.invalidHandshake
                }
                let (proof, operationUUID) = try makeProof(challenge, identity: identity, membershipEpoch: membershipEpoch, operation: operation)
                try await ClusterHandshakeFrame.send(proof, operation: operation, to: handshake, limit: ClusterLinkWorkerSession.maximumProofBytes)
                try await handshake.finishSending()
                guard try await ClusterHandshakeFrame.receive(from: handshake, operation: operation, limit: 1) == enrolled,
                      try await handshake.receiveFrame(maximumPayloadBytes: 1) == nil else {
                    throw ClusterEnrolledLinkError.invalidHandshake
                }
                return operationUUID
            }
        } catch {
            link.cancel()
            throw error
        }
    }

    private static func makeProof(
        _ bytes: Data, identity: ClusterNodeAgentTransportIdentity, membershipEpoch: ClusterMembershipEpoch, operation: UUID?
    ) throws -> (Data, UUID) {
        let challenge = try ClusterSessionWireContract.decodeChallenge(bytes, operation: operation)
        let certificate = identity.certificateIdentity
        let credential = ClusterSessionCredential.x509CredentialID(leafCertificateSHA256: identity.certificateSHA256)
        let now = try milliseconds()
        guard challenge.clusterID == certificate.clusterID, challenge.nodeID == certificate.nodeID,
              challenge.subjectID == ClusterSessionCredential.x509SubjectID(identity: certificate),
              challenge.credentialID == credential, challenge.membershipEpoch == membershipEpoch,
              challenge.issuedAtMilliseconds <= now + 2_000, now < challenge.expiresAtMilliseconds,
              challenge.expiresAtMilliseconds - challenge.issuedAtMilliseconds <= ClusterSessionContract.maximumChallengeLifetimeMilliseconds,
              bytes == (try challenge.canonicalData()), let operationUUID = UUID(uuidString: challenge.challengeID) else {
            throw ClusterEnrolledLinkError.unauthorizedPeer
        }
        var key: SecKey?
        guard SecIdentityCopyPrivateKey(identity.securityIdentity, &key) == errSecSuccess, let key,
              let signature = SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, bytes as CFData, nil) else {
            throw ClusterEnrolledLinkError.unauthorizedPeer
        }
        let proof = try ClusterSessionProof(credentialID: credential, signatureDERBase64: (signature as Data).base64EncodedString())
        return (try ControlPlaneCanonicalJSON.encode(proof), operation ?? operationUUID)
    }

    package static func milliseconds() throws -> UInt64 {
        guard let value = UInt64(exactly: (Date().timeIntervalSince1970 * 1_000).rounded(.down)), value <= UInt64(Int64.max) else {
            throw ClusterEnrolledLinkError.invalidClock
        }
        return value
    }
}
