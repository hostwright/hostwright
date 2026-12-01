import Foundation
import HostwrightControlPlane
import HostwrightState
@preconcurrency import Security
import X509

struct ClusterControlLeafRenewal {
    private let repository: ClusterControlLeafRenewalRepository
    private let isolatedKeychain: SecKeychain?

    init(store: SQLiteStateStore, keychain: SecKeychain?) {
        repository = ClusterControlLeafRenewalRepository(store: store)
        isolatedKeychain = keychain
    }

    func identity(
        authority: ClusterWorkerRemovalAuthority, lifecycle: ClusterCertificateLifecycle,
        metadata: ClusterCertificateLifecycleMetadata, now: Date
    ) throws -> ClusterCertificateIdentityHandle {
        let cluster = ClusterID(uuid: authority.clusterUUID)
        let node = ClusterNodeID(uuid: authority.controlNodeUUID)
        guard let generationValue = UInt64(exactly: authority.authorityGeneration), metadata.clusterID == cluster,
              metadata.nodeID == node, metadata.currentGeneration.value == generationValue,
              let active = metadata.generations.first(where: { $0.generation == metadata.currentGeneration }),
              active.authority.authority.certificateSHA256 == authority.authoritySHA256,
              let bootstrap = active.leaves.first(where: { $0.identity.role == .nodeAgentClient }) else {
            throw ClusterCertificateRotationError.unavailable
        }
        let generation = try ClusterCertificateGeneration(generationValue)
        let trust = try metadata.trustBundle()
        let verifier = try ClusterMutualTLSVerifier(trustBundle: trust)
        let timestamp = try ClusterEnrollmentToken.milliseconds(now)
        let bootstrapExpiry = try ClusterEnrollmentToken.milliseconds(
            Certificate(derEncoded: Array(bootstrap.certificateDER)).notValidAfter
        )

        func verified(
            _ record: ClusterControlLeafRenewalRepository.Credential, at milliseconds: Int64
        ) throws -> ClusterWorkerEnrollmentCertificates {
            let bytes = Data(record.certificatesJSON.utf8)
            let certificates = try JSONDecoder().decode(ClusterWorkerEnrollmentCertificates.self, from: bytes)
            guard milliseconds >= 0, try ControlPlaneCanonicalJSON.encode(certificates) == bytes,
                  certificates.authorityDER == active.authority.authority.certificateDER,
                  try certificates.leafExpiresAtMilliseconds() == record.expiresAtMilliseconds else {
                throw ClusterCertificateRotationError.invalidCertificate
            }
            for (role, der) in [(ClusterCertificateRole.nodeAgentServer, certificates.nodeAgentServerDER),
                                (.nodeAgentClient, certificates.nodeAgentClientDER)] {
                _ = try verifier.verify(
                    peerCertificateDER: der,
                    expectedIdentity: ClusterCertificateIdentity(clusterID: cluster, nodeID: node, role: role, generation: generation),
                    nowMilliseconds: UInt64(milliseconds)
                )
            }
            return certificates
        }

        let renewed = try repository.resolve(authority: authority, bootstrapExpiry: bootstrapExpiry, now: timestamp) { owner in
            let requests = try keychain().prepareWorkerCertificateRequests(
                clusterID: cluster, nodeID: node, generation: generation, owner: owner, createIfMissing: true
            )
            let keys = try requests.validatedPublicKeys(clusterUUID: authority.clusterUUID, nodeUUID: authority.controlNodeUUID)
            let issued = try lifecycle.signWorkerKeys(
                keys, clusterUUID: authority.clusterUUID, controlNodeUUID: authority.controlNodeUUID,
                workerNodeUUID: authority.controlNodeUUID, authorityGeneration: authority.authorityGeneration,
                authoritySHA256: authority.authoritySHA256, now: now
            )
            return try ClusterCertificateRotationRepository.Certificates(
                json: String(decoding: ControlPlaneCanonicalJSON.encode(issued), as: UTF8.self),
                serverSHA256: ClusterEnrollmentToken.digest(issued.nodeAgentServerDER),
                clientSHA256: ClusterEnrollmentToken.digest(issued.nodeAgentClientDER), expiresAt: issued.leafExpiresAtMilliseconds()
            )
        } install: { record in
            let certificates = try verified(record, at: timestamp)
            _ = try keychain().installWorkerCertificates(
                certificates, clusterID: cluster, nodeID: node, generation: generation, owner: record.owner
            )
        } retire: { record in
            _ = try verified(record, at: min(timestamp, record.expiresAtMilliseconds - 1))
            try keychain().removeWorkerCredentialPair(clusterID: cluster, nodeID: node, generation: generation, owner: record.owner)
        }
        guard let renewed else {
            guard bootstrapExpiry > timestamp else { throw ClusterCertificateRotationError.unavailable }
            _ = try verifier.verify(
                peerCertificateDER: bootstrap.certificateDER, expectedIdentity: bootstrap.identity, nowMilliseconds: UInt64(timestamp)
            )
            return try lifecycle.identity(role: .nodeAgentClient, generation: generation, now: now)
        }
        let certificates = try verified(renewed, at: timestamp)
        return try keychain().workerIdentity(
            clusterID: cluster, nodeID: node, generation: generation, owner: renewed.owner, role: .nodeAgentClient,
            fingerprint: ClusterEnrollmentToken.digest(certificates.nodeAgentClientDER), authorityDER: certificates.authorityDER
        )
    }

    private func keychain() throws -> ClusterCertificateKeychainStore {
        if let isolatedKeychain { return ClusterCertificateKeychainStore(keychain: isolatedKeychain) }
        return try ClusterCertificateKeychainStore.productionDefault()
    }
}
