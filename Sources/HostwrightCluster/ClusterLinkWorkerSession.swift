import CryptoKit
import Foundation

public enum ClusterLinkWorkerSessionError: Error, Equatable, Sendable {
    case unexpectedPeerRole
    case authorityMismatch
    case invalidState
    case proofTooLarge
}

/// A worker owns one instance per authenticated transport connection. All
/// challenge and proof traffic for an instance stays on that same connection.
public actor ClusterLinkWorkerSession {
    public static let maximumProofBytes = 512

    private enum State {
        case ready
        case pending(ClusterSessionChallenge)
        case authenticated(ClusterAuthenticatedSession, ClusterSessionHandoff)
        case closed
    }

    private let client: ClusterNodeAgentAuthenticatedClient
    private let authority: ClusterSessionAuthority
    private var state = State.ready
    private var operationUUID: UUID?

    public init(
        authenticatedPeer: ClusterLinkTLSPeer,
        authority: ClusterSessionAuthority
    ) throws {
        guard case .client(let client) = authenticatedPeer else {
            throw ClusterLinkWorkerSessionError.unexpectedPeerRole
        }
        guard authority.clusterID == client.peer.identity.clusterID,
              authority.nodeID == client.peer.identity.nodeID else {
            throw ClusterLinkWorkerSessionError.authorityMismatch
        }
        self.client = client
        self.authority = authority
    }

    public func issueChallenge(nowMilliseconds: UInt64) throws -> Data {
        try issueChallenge(nowMilliseconds: nowMilliseconds, operationUUID: nil)
    }

    func issueChallenge(nowMilliseconds: UInt64, operationUUID: UUID?) throws -> Data {
        guard case .ready = state else { throw ClusterLinkWorkerSessionError.invalidState }
        state = .closed
        let challenge = try authority.issueChallenge(
            credentialID: client.sessionCredential.credentialID,
            nowMilliseconds: nowMilliseconds,
            operationUUID: operationUUID
        )
        let encoded = try challenge.canonicalData()
        state = .pending(challenge)
        return encoded
    }

    public func acceptProof(_ bytes: Data, nowMilliseconds: UInt64) throws -> ClusterSessionHandoff {
        guard case .pending(let challenge) = state else { throw ClusterLinkWorkerSessionError.invalidState }
        state = .closed
        guard bytes.count <= Self.maximumProofBytes else { throw ClusterLinkWorkerSessionError.proofTooLarge }
        let proof = try ClusterSessionWireContract.decodeProof(bytes)
        guard proof.credentialID == client.sessionCredential.credentialID else {
            throw ClusterSessionError.credentialIDMismatch
        }

        // Confirm the proof uses the TLS-observed key before consulting the authority's credential catalog.
        let key = try P256.Signing.PublicKey(x963Representation: client.sessionCredential.p256X963PublicKey)
        guard let decoded = Data(base64Encoded: proof.signatureDERBase64) else {
            throw ClusterSessionError.credentialProofMalformed
        }
        let signature = try P256.Signing.ECDSASignature(derRepresentation: decoded)
        guard key.isValidSignature(signature, for: try challenge.canonicalData()) else {
            throw ClusterSessionError.credentialProofRejected
        }

        let session = try authority.authenticate(challenge, proof: proof, nowMilliseconds: nowMilliseconds)
        do {
            let handoff = try authority.bootstrapConsumer(
                from: session,
                subjectID: client.sessionCredential.subjectID,
                nowMilliseconds: nowMilliseconds
            )
            operationUUID = challenge.operationUUID
            state = .authenticated(session, handoff)
            return handoff
        } catch {
            try authority.close(session)
            throw error
        }
    }

    var authenticatedOperationUUID: UUID? {
        guard case .authenticated(let session, _) = state else { return nil }
        return operationUUID ?? UUID(uuidString: session.challengeID)
    }

    /// Recheck the authority before handing the authenticated identity to a local consumer.
    public func verifiedHandoff(nowMilliseconds: UInt64) throws -> ClusterSessionHandoff {
        guard case .authenticated(_, let handoff) = state else { throw ClusterLinkWorkerSessionError.invalidState }
        try client.authorize(handoff, using: authority, nowMilliseconds: nowMilliseconds)
        return handoff
    }

    func handoffValidator(for link: ClusterQUICLink, nowMilliseconds: UInt64) throws -> @Sendable () throws -> Void {
        let handoff = try verifiedHandoff(nowMilliseconds: nowMilliseconds)
        guard link.isActive else { throw ClusterQUICLinkError.closed }
        return { [client, authority, link] in
            try Task.checkCancellation()
            guard link.isActive else { throw ClusterQUICLinkError.closed }
            try client.authorize(handoff, using: authority, nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
            guard link.isActive else { throw ClusterQUICLinkError.closed }
        }
    }

    package func verifiedControlPeerAndHandoff(
        nowMilliseconds: UInt64
    ) throws -> (peer: ClusterCertificatePeer, handoff: ClusterSessionHandoff) {
        let handoff = try verifiedHandoff(nowMilliseconds: nowMilliseconds)
        return (client.peer, handoff)
    }

    public func close() throws {
        let previous = state
        state = .closed
        if case .authenticated(let session, _) = previous {
            try authority.close(session)
        }
    }
}
