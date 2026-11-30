import Foundation
import HostwrightControlPlane
import HostwrightState
@preconcurrency import Security

package struct ClusterWorkerCertificateRotationRequest: Codable, Equatable, Sendable {
    package let rotationUUID: UUID
    package let requests: ClusterWorkerCertificateRequests

    package init(rotationUUID: UUID, requests: ClusterWorkerCertificateRequests) {
        self.rotationUUID = rotationUUID
        self.requests = requests
    }
}

/// Control-side rotation on the ordinary authenticated worker connection and its dedicated proof link.
package struct ClusterControlCertificateRotation: @unchecked Sendable {
    private let store: SQLiteStateStore
    private let repository: ClusterCertificateRotationRepository
    private let isolatedKeychain: SecKeychain?

    package init(store: SQLiteStateStore) {
        self.store = store
        self.repository = ClusterCertificateRotationRepository(store: store)
        self.isolatedKeychain = nil
    }

    package init(store: SQLiteStateStore, keychain: SecKeychain) {
        self.store = store
        self.repository = ClusterCertificateRotationRepository(store: store)
        self.isolatedKeychain = keychain
    }

    package func issue(
        _ request: ClusterWorkerCertificateRotationRequest,
        authenticatedWorker: ClusterCertificatePeer, now: Date = Date()
    ) throws -> ClusterWorkerEnrollmentCertificates {
        let worker = try Self.workerUUID(authenticatedWorker)
        guard let cluster = UUID(uuidString: authenticatedWorker.identity.clusterID.rawValue) else {
            throw ClusterCertificateRotationError.unavailable
        }
        let keys = try request.requests.validatedPublicKeys(clusterUUID: cluster, nodeUUID: worker)
        let encodedRequests = try ControlPlaneCanonicalJSON.encode(request.requests)
        let timestamp = try ClusterEnrollmentToken.milliseconds(now)
        let json = try repository.prepareControlRotation(
            nodeUUID: worker, presentedSHA256: authenticatedWorker.certificateSHA256,
            rotationUUID: request.rotationUUID, requestsSHA256: ClusterEnrollmentToken.digest(encodedRequests),
            now: timestamp, authorize: { try Self.requireWorker(authenticatedWorker, scope: $0, now: timestamp) }
        ) { scope in
            let lifecycle = try controlLifecycle()
            let certificates = try lifecycle.signWorkerKeys(
                keys, clusterUUID: scope.clusterUUID, controlNodeUUID: scope.controlNodeUUID,
                workerNodeUUID: scope.nodeUUID, authorityGeneration: scope.generation,
                authoritySHA256: scope.authoritySHA256, now: now
            )
            return try ClusterCertificateRotationRepository.Certificates(
                json: String(decoding: ControlPlaneCanonicalJSON.encode(certificates), as: UTF8.self),
                serverSHA256: ClusterEnrollmentToken.digest(certificates.nodeAgentServerDER),
                clientSHA256: ClusterEnrollmentToken.digest(certificates.nodeAgentClientDER),
                expiresAt: certificates.leafExpiresAtMilliseconds()
            )
        }
        return try JSONDecoder().decode(ClusterWorkerEnrollmentCertificates.self, from: Data(json.utf8))
    }

    package func authorizeProof(
        rotationUUID: UUID, authenticatedWorker: ClusterCertificatePeer, now: Date = Date()
    ) throws {
        let node = try Self.workerUUID(authenticatedWorker)
        let timestamp = try ClusterEnrollmentToken.milliseconds(now)
        try repository.authorizeControlRotationProof(
            nodeUUID: node, presentedSHA256: authenticatedWorker.certificateSHA256, rotationUUID: rotationUUID, now: timestamp
        ) { try Self.requireWorker(authenticatedWorker, scope: $0, now: timestamp) }
    }

    package func publish(
        rotationUUID: UUID, authenticatedWorker: ClusterCertificatePeer, now: Date = Date()
    ) throws {
        let node = try Self.workerUUID(authenticatedWorker)
        let timestamp = try ClusterEnrollmentToken.milliseconds(now)
        try repository.finishControlRotation(
            nodeUUID: node, presentedSHA256: authenticatedWorker.certificateSHA256, rotationUUID: rotationUUID, now: timestamp
        ) { try Self.requireWorker(authenticatedWorker, scope: $0, now: timestamp) }
    }

    private func controlLifecycle() throws -> ClusterCertificateLifecycle {
        let directory = try ClusterCertificateLifecycle.controlMetadataDirectory(for: store.configuration)
        if let isolatedKeychain {
            return try ClusterCertificateLifecycle(metadataDirectory: directory, keychain: isolatedKeychain)
        }
        return try ClusterCertificateLifecycle(metadataDirectory: directory)
    }

    private static func workerUUID(_ peer: ClusterCertificatePeer) throws -> UUID {
        guard peer.identity.role == .nodeAgentServer, let node = UUID(uuidString: peer.identity.nodeID.rawValue) else {
            throw ClusterCertificateRotationError.unavailable
        }
        return node
    }

    private static func requireWorker(
        _ peer: ClusterCertificatePeer, scope: ClusterCertificateRotationRepository.Scope, now: Int64
    ) throws {
        guard peer.identity.role == .nodeAgentServer, now >= 0,
              peer.identity.clusterID == ClusterID(uuid: scope.clusterUUID),
              peer.identity.nodeID == ClusterNodeID(uuid: scope.nodeUUID),
              peer.identity.generation.value == UInt64(exactly: scope.generation),
              peer.authorityCertificateSHA256 == scope.authoritySHA256,
              peer.notValidBeforeMilliseconds <= UInt64(now), UInt64(now) < peer.notValidAfterMilliseconds else {
            throw ClusterCertificateRotationError.unavailable
        }
    }
}
