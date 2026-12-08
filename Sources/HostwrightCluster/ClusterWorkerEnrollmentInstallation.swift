import Foundation
import HostwrightState
@preconcurrency import Security

package struct ClusterWorkerEnrollmentInstallation: @unchecked Sendable {
    private let repository: ClusterWorkerMembershipRepository
    private let isolatedKeychain: SecKeychain?

    package init(store: SQLiteStateStore) {
        repository = ClusterWorkerMembershipRepository(store: store)
        isolatedKeychain = nil
    }

    package init(store: SQLiteStateStore, keychain: SecKeychain) {
        repository = ClusterWorkerMembershipRepository(store: store)
        isolatedKeychain = keychain
    }

    package func prepare(
        for token: ClusterEnrollmentToken, now: Date = Date(), receiptOnly: Bool = false
    ) throws -> ClusterWorkerCertificateRequests {
        try token.validate(at: now, receiptOnly: receiptOnly)
        return try repository.prepare(
            token.invitation, nowMilliseconds: ClusterEnrollmentToken.milliseconds(now), receiptOnly: receiptOnly
        ) { createIfMissing in
            try keychain().prepareWorkerCertificateRequests(for: token, createIfMissing: createIfMissing)
        }
    }

    /// Receipts must come from the verified control peer on the enrolled connection.
    package func install(
        _ receipt: ClusterWorkerEnrollmentReceipt, for token: ClusterEnrollmentToken,
        matching requests: ClusterWorkerCertificateRequests, authenticatedControl: ClusterCertificatePeer,
        now: Date = Date(), receiptOnly: Bool = false
    ) throws {
        try token.validate(at: now, receiptOnly: receiptOnly)
        let invitation = token.invitation
        let timestamp = try ClusterEnrollmentToken.milliseconds(now)
        let observedAt = UInt64(timestamp)
        guard authenticatedControl.identity == (try token.certificateIdentity(
            node: invitation.controlNodeUUID, role: .nodeAgentClient
        )), authenticatedControl.authorityCertificateSHA256 == invitation.authoritySHA256,
           authenticatedControl.notValidBeforeMilliseconds <= observedAt,
           observedAt < authenticatedControl.notValidAfterMilliseconds else {
            throw ClusterWorkerCredentialError.invalidAuthority
        }
        let certificates = receipt.certificates
        try certificates.verify(for: token, matching: requests, now: now)
        try repository.install(
            invitation, membershipEpoch: receipt.membershipEpoch,
            serverSHA256: ClusterEnrollmentToken.digest(certificates.nodeAgentServerDER),
            clientSHA256: ClusterEnrollmentToken.digest(certificates.nodeAgentClientDER),
            expiresAtMilliseconds: certificates.leafExpiresAtMilliseconds(), authorityDER: certificates.authorityDER,
            nowMilliseconds: timestamp, receiptOnly: receiptOnly,
            retireCredentialOwner: { owner in
                try keychain().removeWorkerCredentialPair(
                    clusterID: ClusterID(uuid: invitation.clusterUUID), nodeID: ClusterNodeID(uuid: invitation.workerNodeUUID),
                    generation: ClusterCertificateGeneration(UInt64(invitation.authorityGeneration)), owner: owner
                )
            }
        ) {
            _ = try keychain().installWorkerCertificates(certificates, for: token)
        }
    }

    package func requireRejoinInvitation(
        _ token: ClusterEnrollmentToken, now: Date = Date(), receiptOnly: Bool = false
    ) throws {
        try token.validate(at: now, receiptOnly: receiptOnly)
        guard token.invitation.isRejoin, try repository.installedEnrollmentCredential(
            for: token.invitation, nowMilliseconds: ClusterEnrollmentToken.milliseconds(now), receiptOnly: receiptOnly
        ) == nil else { throw ClusterWorkerCredentialError.invalidAuthority }
    }

    package func installedReceipt(
        for token: ClusterEnrollmentToken, now: Date = Date(), receiptOnly: Bool = false
    ) throws -> ClusterWorkerEnrollmentReceipt? {
        try token.validate(at: now, receiptOnly: receiptOnly)
        guard let credential = try repository.installedEnrollmentCredential(
            for: token.invitation, nowMilliseconds: ClusterEnrollmentToken.milliseconds(now), receiptOnly: receiptOnly
        ) else { return nil }
        let server = try activeIdentity(role: .nodeAgentServer, credential: credential, now: now)
        let client = try activeIdentity(role: .nodeAgentClient, credential: credential, now: now)
        guard try repository.workerCredential() == credential else { throw ClusterWorkerCredentialError.conflictingReplay }
        return try ClusterWorkerEnrollmentReceipt(
            certificates: ClusterWorkerEnrollmentCertificates(
                authorityDER: credential.authorityDER,
                nodeAgentServerDER: server.credential.certificateDER,
                nodeAgentClientDER: client.credential.certificateDER
            ),
            membershipEpoch: credential.membershipEpoch
        )
    }

    package func activeIdentity(
        role: ClusterCertificateRole, now: Date = Date()
    ) throws -> ClusterCertificateIdentityHandle {
        guard role == .nodeAgentServer || role == .nodeAgentClient else { throw ClusterWorkerCredentialError.unavailable }
        return try activeIdentity(role: role, credential: repository.workerCredential(), now: now)
    }

    package func serverTransport(
        for credential: ClusterWorkerMembershipRepository.Credential, now: Date, removalOnly: Bool = false
    ) throws -> ClusterNodeAgentTransportSecurityAdapter {
        let current = try removalOnly ? repository.workerRemovalCredential() : repository.workerCredential()
        guard current == credential,
              let value = UInt64(exactly: credential.generation) else {
            throw ClusterWorkerCredentialError.invalidAuthority
        }
        let cluster = ClusterID(uuid: credential.clusterUUID)
        let generation = try ClusterCertificateGeneration(value)
        let authority = try ClusterCertificateAuthority(
            clusterID: cluster, generation: generation, certificateDER: credential.authorityDER
        )
        guard authority.certificateSHA256 == credential.authoritySHA256 else {
            throw ClusterWorkerCredentialError.invalidAuthority
        }
        return try ClusterNodeAgentTransportSecurityAdapter(
            side: .server, clusterID: cluster, localNodeID: ClusterNodeID(uuid: credential.nodeUUID),
            peerNodeID: ClusterNodeID(uuid: credential.controlNodeUUID), peerGeneration: generation,
            localIdentity: activeIdentity(role: .nodeAgentServer, credential: credential, now: now),
            trustBundle: ClusterCertificateTrustBundle(clusterID: cluster, activeGeneration: generation, authorities: [authority]),
            nowMilliseconds: UInt64(ClusterEnrollmentToken.milliseconds(now))
        )
    }

    private func activeIdentity(
        role: ClusterCertificateRole, credential: ClusterWorkerMembershipRepository.Credential, now: Date
    ) throws -> ClusterCertificateIdentityHandle {
        let timestamp = try ClusterEnrollmentToken.milliseconds(now)
        guard credential.expiresAtMilliseconds > timestamp,
              let generationValue = UInt64(exactly: credential.generation) else {
            throw ClusterWorkerCredentialError.unavailable
        }
        let cluster = ClusterID(uuid: credential.clusterUUID)
        let node = ClusterNodeID(uuid: credential.nodeUUID)
        let generation = try ClusterCertificateGeneration(generationValue)
        let fingerprint = role == .nodeAgentServer ? credential.serverSHA256 : credential.clientSHA256
        let identity = try keychain().workerIdentity(
            clusterID: cluster, nodeID: node, generation: generation,
            owner: credential.owner, role: role, fingerprint: fingerprint, authorityDER: credential.authorityDER
        )
        let authority = try ClusterCertificateAuthority(
            clusterID: cluster, generation: generation, certificateDER: credential.authorityDER
        )
        guard authority.certificateSHA256 == credential.authoritySHA256 else {
            throw ClusterWorkerCredentialError.invalidAuthority
        }
        let verifier = try ClusterMutualTLSVerifier(trustBundle: ClusterCertificateTrustBundle(
            clusterID: cluster, activeGeneration: generation, authorities: [authority]
        ))
        _ = try verifier.verify(
            peerCertificateDER: identity.credential.certificateDER, expectedIdentity: identity.credential.identity,
            nowMilliseconds: UInt64(timestamp)
        )
        return identity
    }

    func receiptRecoveryProof(
        for token: ClusterEnrollmentToken, context: ClusterEnrollmentProofContext,
        now: Date = Date(), receiptOnly: Bool = false
    ) throws -> ClusterEnrollmentRecoveryProof {
        try token.validate(at: now, receiptOnly: receiptOnly)
        let invitation = token.invitation
        if receiptOnly {
            _ = try repository.installedEnrollmentCredential(
                for: invitation, nowMilliseconds: ClusterEnrollmentToken.milliseconds(now), receiptOnly: true
            )
        }
        return try keychain().proveEnrollmentKeyOwnership(
            for: invitation, message: ClusterEnrollmentRecoveryProof.input(invitation: invitation, context: context)
        )
    }

    private func keychain() throws -> ClusterCertificateKeychainStore {
        if let isolatedKeychain { return ClusterCertificateKeychainStore(keychain: isolatedKeychain) }
        return try ClusterCertificateKeychainStore.productionDefault()
    }
}
