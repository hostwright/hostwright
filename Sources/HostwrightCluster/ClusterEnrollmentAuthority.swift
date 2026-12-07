import Foundation
import HostwrightControlPlane
import HostwrightSecrets
import HostwrightState
@preconcurrency import Security

public struct ClusterEnrollmentAuthority: @unchecked Sendable {
    private let repository: ClusterEnrollmentRepository
    private let removalRepository: ClusterWorkerRemovalRepository
    private let controlLeafRenewal: ClusterControlLeafRenewal
    private let configuration: StateStoreConfiguration
    private let keychain: MacOSKeychainSecretStore
    private let keychainService: String
    private let credentialKeychain: SecKeychain?
    private let clock: @Sendable () -> Date

    public init(store: SQLiteStateStore) {
        self.init(store: store, credentialKeychain: nil, clock: Date.init)
    }

    package init(store: SQLiteStateStore, keychain: SecKeychain, clock: @escaping @Sendable () -> Date = Date.init) {
        self.init(store: store, credentialKeychain: keychain, clock: clock)
    }

    private init(store: SQLiteStateStore, credentialKeychain: SecKeychain?, clock: @escaping @Sendable () -> Date) {
        repository = ClusterEnrollmentRepository(store: store)
        removalRepository = ClusterWorkerRemovalRepository(store: store)
        controlLeafRenewal = ClusterControlLeafRenewal(store: store, keychain: credentialKeychain)
        configuration = store.configuration
        self.credentialKeychain = credentialKeychain
        self.clock = clock
        if let credentialKeychain {
            keychain = MacOSKeychainSecretStore(keychain: credentialKeychain)
        } else {
            keychain = MacOSKeychainSecretStore()
        }
        keychainService = "dev.hostwright.cluster.enrollment.\(ClusterEnrollmentToken.digest(Data(store.path.utf8)))"
    }

    public func issue(
        nodeName: String, address: String?, rejoin: Bool = false, expectedWorkerUUID: UUID? = nil
    ) throws -> ClusterEnrollmentToken {
        let endpoint = try address.map(ClusterEnrollmentAddress.init)
        try pruneExpired()
        let now = clock()
        let tokenID = UUID()
        let secret = try ClusterEnrollmentToken.newSecret()
        let reference = try keychainReference(for: tokenID)
        let invitation = try repository.reserve(
            tokenID: tokenID, secretSHA256: ClusterEnrollmentToken.digest(secret),
            nodeName: nodeName.lowercased(), nodeAddress: endpoint?.value,
            nowMilliseconds: ClusterEnrollmentToken.milliseconds(now), rejoin: rejoin, expectedWorkerUUID: expectedWorkerUUID,
            verifyAuthority: verifyControlCredentials,
            saveSecret: {
                _ = try keychain.create(
                    reference: reference, value: HostwrightSecretValue(secret.base64EncodedString()), itemID: tokenID
                )
            }
        )
        return try ClusterEnrollmentToken(invitation: invitation, secret: secret)
    }

    public func makeChallenge() throws -> Data {
        try ClusterEnrollmentToken.newSecret()
    }

    public func controlProof(
        tokenID: UUID, requests: ClusterWorkerCertificateRequests, channelBinding: Data, challenge: Data
    ) throws -> Data {
        let (token, _) = try load(tokenID: tokenID, now: clock())
        let context = try requests.proofContext(channelBinding: channelBinding, challenge: challenge)
        return try token.proof(by: .control, context: context, now: clock())
    }

    public func enrollWorkerWithReceipt(
        tokenID: UUID, proof: Data, requests: ClusterWorkerCertificateRequests, channelBinding: Data, challenge: Data
    ) throws -> ClusterWorkerEnrollmentReceipt {
        let (token, digest) = try load(tokenID: tokenID, now: clock())
        let context = try requests.proofContext(channelBinding: channelBinding, challenge: challenge)
        try token.verify(proof: proof, by: .worker, context: context, now: clock())
        let keys = try requests.validatedPublicKeys(for: token.invitation)
        var removedRejoinSecret = false
        let result: (worker: ClusterEnrollmentRepository.SignedWorker, membershipEpoch: Int64)
        do {
            result = try repository.enroll(
                token.invitation, secretSHA256: digest, nowMilliseconds: { try ClusterEnrollmentToken.milliseconds(clock()) },
                consumeRejoinSecret: {
                    try discardSecret(tokenID)
                    removedRejoinSecret = true
                }
            ) {
                let certificates = try controlLifecycle().signWorkerKeys(keys, for: token.invitation, now: clock())
                return try ClusterEnrollmentRepository.SignedWorker(
                    authorityDER: certificates.authorityDER, serverDER: certificates.nodeAgentServerDER,
                    clientDER: certificates.nodeAgentClientDER, leafExpiresAtMilliseconds: certificates.leafExpiresAtMilliseconds()
                )
            }
        } catch {
            if removedRejoinSecret { try? repository.withdraw(token.invitation) {} }
            throw error
        }
        // SQLite already fences redemption. Expiry cleanup can retry an interrupted Keychain deletion.
        if !token.invitation.isRejoin { try? discardSecret(tokenID) }
        return try ClusterWorkerEnrollmentReceipt(
            certificates: ClusterWorkerEnrollmentCertificates(
                authorityDER: result.worker.authorityDER, nodeAgentServerDER: result.worker.serverDER,
                nodeAgentClientDER: result.worker.clientDER
            ),
            membershipEpoch: result.membershipEpoch
        )
    }

    package func withdraw(_ invitation: ClusterEnrollmentInvitation) throws {
        try repository.withdraw(invitation) {
            try discardSecret(invitation.tokenID)
        }
    }

    package func invitationsForDial(
        after cursor: UUID? = nil, excluding acknowledged: Set<UUID> = []
    ) throws -> [ClusterEnrollmentInvitation] {
        try repository.invitationsForDial(
            nowMilliseconds: ClusterEnrollmentToken.milliseconds(clock()), after: cursor, excluding: acknowledged
        )
    }

    func receiptOnlyDial(_ invitation: ClusterEnrollmentInvitation) throws -> Bool {
        let now = try ClusterEnrollmentToken.milliseconds(clock())
        do {
            let pending = try repository.available(tokenID: invitation.tokenID, nowMilliseconds: now)
            guard pending.invitation == invitation else { throw ClusterEnrollmentStateError.unavailableInvitation }
            return false
        } catch ClusterEnrollmentStateError.unavailableInvitation {
            try requireRecoverableReceipt(for: invitation)
            return !invitation.isCurrent(at: now)
        }
    }

    func pendingEnrollmentProof(
        for invitation: ClusterEnrollmentInvitation, context: ClusterEnrollmentProofContext
    ) throws -> Data {
        let now = clock()
        let (token, _) = try load(tokenID: invitation.tokenID, now: now)
        guard token.invitation == invitation else { throw ClusterEnrollmentStateError.unavailableInvitation }
        return try token.proof(by: .control, context: context, now: now)
    }

    func requireRecoverableReceipt(for invitation: ClusterEnrollmentInvitation) throws {
        _ = try recoveredReceipt(for: invitation)
    }

    func recoverReceipt(
        for invitation: ClusterEnrollmentInvitation, requests: ClusterWorkerCertificateRequests,
        context: ClusterEnrollmentProofContext, proof: ClusterEnrollmentRecoveryProof
    ) throws -> ClusterWorkerEnrollmentReceipt {
        let receipt = try recoveredReceipt(for: invitation)
        try proof.verify(for: invitation, requests: requests, certificates: receipt.certificates, context: context)
        return receipt
    }

    func controlClientIdentity() throws -> ClusterCertificateIdentityHandle {
        guard let authority = try removalRepository.controlAuthority() else { throw ClusterEnrollmentStateError.controlUnavailable }
        return try controlTransportMaterial(for: authority).identity
    }

    package func controlTransportMaterial(for authority: ClusterWorkerRemovalAuthority) throws -> (
        identity: ClusterCertificateIdentityHandle, trust: ClusterCertificateTrustBundle
    ) {
        let lifecycle = try controlLifecycle()
        guard let metadata = try lifecycle.recoverControlIdentity(
            clusterID: ClusterID(uuid: authority.clusterUUID), nodeID: ClusterNodeID(uuid: authority.controlNodeUUID)
        ) else { throw ClusterEnrollmentStateError.controlUnavailable }
        return (try controlLeafRenewal.identity(authority: authority, lifecycle: lifecycle, metadata: metadata, now: clock()),
                try metadata.trustBundle())
    }

    package func restoreInventoryTransportMaterial(for target: ClusterRestoreInventoryRepository.DialTarget) throws -> (
        identity: ClusterCertificateIdentityHandle, trust: ClusterCertificateTrustBundle
    ) {
        try withStoredRestoreAuthority(
            clusterUUID: target.request.clusterUUID, controlNodeUUID: target.request.controlNodeUUID,
            generation: target.authorityGeneration, authoritySHA256: target.authoritySHA256
        ) { stored, retained, now in
            let cluster = retained.clusterID
            let node = retained.nodeID
            let generation = retained.generation
            let authority = retained.authority.authority
            let trust = try ClusterCertificateTrustBundle(clusterID: cluster, activeGeneration: generation, authorities: [authority])
            if let existing = target.existingControlLeaf {
                try stored.validateGeneration(retained, authorityOnly: true)
                let bytes = Data(existing.certificatesJSON.utf8)
                let certificates = try JSONDecoder().decode(ClusterWorkerEnrollmentCertificates.self, from: bytes)
                guard try ControlPlaneCanonicalJSON.encode(certificates) == bytes,
                      certificates.authorityDER == authority.certificateDER,
                      try certificates.leafExpiresAtMilliseconds() == existing.expiresAtMilliseconds else {
                    throw ClusterCertificateRotationError.invalidCertificate
                }
                let verifier = ClusterMutualTLSVerifier(trustBundle: trust)
                let stamp = UInt64(try ClusterEnrollmentToken.milliseconds(now))
                let expected = try ClusterCertificateIdentity(clusterID: cluster, nodeID: node, role: .nodeAgentClient, generation: generation)
                let peer = try verifier.verify(peerCertificateDER: certificates.nodeAgentClientDER, expectedIdentity: expected, nowMilliseconds: stamp)
                if let installed = try? stored.workerIdentity(
                    clusterID: cluster, nodeID: node, generation: generation, owner: existing.owner, role: .nodeAgentClient,
                    fingerprint: peer.certificateSHA256, authorityDER: authority.certificateDER
                ) {
                    return (installed, trust)
                }
            }
            return (try stored.identityHandle(generation: retained, role: .nodeAgentClient, now: now), trust)
        }
    }

    package func verifyStoredRestoreAuthority(
        clusterUUID: UUID, controlNodeUUID: UUID, generation: Int64, authoritySHA256: String
    ) throws {
        try withStoredRestoreAuthority(
            clusterUUID: clusterUUID, controlNodeUUID: controlNodeUUID, generation: generation, authoritySHA256: authoritySHA256
        ) { stored, retained, _ in
            try stored.validateGeneration(retained, authorityOnly: true)
        }
    }

    private func withStoredRestoreAuthority<Value>(
        clusterUUID: UUID, controlNodeUUID: UUID, generation rawGeneration: Int64, authoritySHA256: String,
        _ body: (ClusterCertificateKeychainStore, ClusterCertificateGenerationCredential, Date) throws -> Value
    ) throws -> Value {
        let cluster = ClusterID(uuid: clusterUUID)
        let node = ClusterNodeID(uuid: controlNodeUUID)
        guard let value = UInt64(exactly: rawGeneration) else { throw ClusterEnrollmentStateError.controlUnavailable }
        let generation = try ClusterCertificateGeneration(value)
        let directory = try ClusterCertificateLifecycle.controlMetadataDirectory(for: configuration)
        let files = try ClusterCertificateLifecycleFileStore(rootURL: directory, createIfMissing: false)
        return try files.withLock(createIfMissing: false) {
            let now = clock()
            let stamp = UInt64(try ClusterEnrollmentToken.milliseconds(now))
            guard try files.loadJournal() == nil, let metadata = try files.loadMetadata(),
                  metadata.clusterID == cluster, metadata.nodeID == node, metadata.currentGeneration == generation,
                  let retained = metadata.generations.first(where: { $0.generation == generation }),
                  retained.authority.authority.certificateSHA256 == authoritySHA256,
                  retained.authority.authority.notValidBeforeMilliseconds <= stamp,
                  stamp < retained.authority.authority.notValidAfterMilliseconds else {
                throw ClusterEnrollmentStateError.controlUnavailable
            }
            let stored = try credentialKeychain.map { ClusterCertificateKeychainStore(keychain: $0) }
                ?? ClusterCertificateKeychainStore.productionDefault()
            return try body(stored, retained, now)
        }
    }

    private func recoveredReceipt(for invitation: ClusterEnrollmentInvitation) throws -> ClusterWorkerEnrollmentReceipt {
        let result = try repository.recoverPublicReceipt(for: invitation, nowMilliseconds: ClusterEnrollmentToken.milliseconds(clock()))
        return try ClusterWorkerEnrollmentReceipt(
            certificates: ClusterWorkerEnrollmentCertificates(
                authorityDER: result.worker.authorityDER, nodeAgentServerDER: result.worker.serverDER,
                nodeAgentClientDER: result.worker.clientDER
            ),
            membershipEpoch: result.membershipEpoch
        )
    }

    public func pruneExpired() throws {
        try repository.pruneExpired(at: ClusterEnrollmentToken.milliseconds(clock()), removeSecret: discardSecret)
    }

    private func load(tokenID: UUID, now: Date) throws -> (ClusterEnrollmentToken, String) {
        let record = try repository.available(tokenID: tokenID, nowMilliseconds: ClusterEnrollmentToken.milliseconds(now))
        let encoded: String
        do {
            let reference = try keychainReference(for: tokenID)
            guard try keychain.check(reference: reference).itemID == tokenID else {
                throw ClusterEnrollmentError.missingSecret
            }
            encoded = try keychain.readString(reference: reference)
        } catch {
            throw ClusterEnrollmentError.missingSecret
        }
        guard let secret = Data(base64Encoded: encoded), secret.count == 32,
              ClusterEnrollmentToken.digest(secret) == record.secretSHA256 else {
            throw ClusterEnrollmentError.missingSecret
        }
        return (try ClusterEnrollmentToken(invitation: record.invitation, secret: secret), record.secretSHA256)
    }

    private func controlLifecycle() throws -> ClusterCertificateLifecycle {
        let metadata = try ClusterCertificateLifecycle.controlMetadataDirectory(for: configuration)
        if let credentialKeychain {
            return try ClusterCertificateLifecycle(metadataDirectory: metadata, keychain: credentialKeychain)
        }
        return try ClusterCertificateLifecycle(metadataDirectory: metadata)
    }

    private func verifyControlCredentials(_ invitation: ClusterEnrollmentInvitation) throws {
        let lifecycle = try controlLifecycle()
        guard let metadata = try lifecycle.recoverControlIdentity(
            clusterID: ClusterID(uuid: invitation.clusterUUID), nodeID: ClusterNodeID(uuid: invitation.controlNodeUUID)
        ), metadata.currentGeneration.value == UInt64(invitation.authorityGeneration),
           metadata.generations.contains(where: {
               $0.generation == metadata.currentGeneration &&
               $0.authority.authority.certificateSHA256 == invitation.authoritySHA256
           }) else {
            throw ClusterEnrollmentStateError.controlUnavailable
        }
    }

    private func discardSecret(_ tokenID: UUID) throws {
        do {
            try keychain.delete(reference: keychainReference(for: tokenID), expectedItemID: tokenID)
        } catch SecretStoreError.notFound {}
    }

    private func keychainReference(for tokenID: UUID) throws -> HostwrightSecretReference {
        try HostwrightSecretReference(service: keychainService, account: tokenID.uuidString.lowercased())
    }
}
