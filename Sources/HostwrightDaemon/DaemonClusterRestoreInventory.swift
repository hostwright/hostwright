import Foundation
import HostwrightCluster
import HostwrightControlPlane
import HostwrightCore
import HostwrightState
import Network

struct DaemonClusterRestoreInventory: Sendable {
    typealias TransportMaterial = @Sendable (ClusterRestoreInventoryRepository.DialTarget) throws -> (
        identity: ClusterCertificateIdentityHandle, trust: ClusterCertificateTrustBundle
    )

    struct Request: Codable {
        let nonce: UUID
        let release: String
        let scope: ClusterRestoreInventoryRequest

        static func decode(_ bytes: Data) throws -> Self {
            try DaemonClusterRestoreInventory.decode(Self.self, bytes: bytes, limit: maximumRequestBytes)
        }

        func audit(payload: Data) -> ClusterExecutionWireAudit.Request {
            .init(scope: .link, operation: scope.recoveryUUID, request: nonce, worker: scope.workerNodeUUID,
                  planSHA256: nil, command: "restore-inventory", payload: payload)
        }
    }

    struct Reply: Codable {
        let nonce: UUID
        let release: String
        let page: ClusterRestoreInventoryPage

        static func decode(_ bytes: Data) throws -> Self {
            try DaemonClusterRestoreInventory.decode(Self.self, bytes: bytes, limit: maximumReplyBytes)
        }
    }

    private static let batchSize = 8
    private static let maximumRequestBytes = 1_024
    private static let maximumReplyBytes = ClusterEnrolledHeartbeat.maximumRestoreReplyBytes
    private let state: ClusterRestoreInventoryRepository
    private let workerState: ClusterWorkerRestoreInventoryRepository
    private let auditRecorder: any ControlSecurityAuditRecording

    init(store: SQLiteStateStore, auditRecorder: any ControlSecurityAuditRecording) {
        state = ClusterRestoreInventoryRepository(store: store)
        workerState = ClusterWorkerRestoreInventoryRepository(store: store)
        self.auditRecorder = auditRecorder
    }

    func sweep(after cursor: UUID?, transportMaterial: @escaping TransportMaterial) async throws -> UUID? {
        let requests = try state.pendingRequests(after: cursor, limit: Self.batchSize)
        await withDiscardingTaskGroup { group in
            for request in requests {
                group.addTask { try? await collect(request, transportMaterial: transportMaterial) }
            }
        }
        return requests.count == Self.batchSize ? requests.last?.workerNodeUUID : nil
    }

    private func collect(_ scope: ClusterRestoreInventoryRequest, transportMaterial: TransportMaterial) async throws {
        try Task.checkCancellation()
        let target = try state.dialTarget(for: scope)
        let (identity, trust) = try transportMaterial(target)
        guard let epoch = UInt64(exactly: target.membershipEpoch), epoch > 0,
              let generation = UInt64(exactly: target.authorityGeneration), trust.activeGeneration.value == generation else {
            throw ClusterEnrolledLinkError.unauthorizedPeer
        }
        let endpoint = try ClusterEnrollmentAddress(target.address)
        let adapter = try ClusterNodeAgentTransportSecurityAdapter(
            side: .client, clusterID: ClusterID(uuid: scope.clusterUUID),
            localNodeID: ClusterNodeID(uuid: scope.controlNodeUUID), peerNodeID: ClusterNodeID(uuid: scope.workerNodeUUID),
            peerGeneration: trust.activeGeneration, localIdentity: identity, trustBundle: trust,
            nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds()
        )
        let link = try await ClusterQUICLink.connect(
            host: NWEndpoint.Host(endpoint.host), port: endpoint.port, adapter: adapter, handshakeTimeout: .seconds(3)
        )
        defer { link.cancel() }
        let now = try ClusterEnrolledLinkHandshake.milliseconds()
        guard case .server(let peer) = link.authenticatedPeer,
              peer.identity.role == .nodeAgentServer, peer.identity.clusterID == ClusterID(uuid: scope.clusterUUID),
              peer.identity.nodeID == ClusterNodeID(uuid: scope.workerNodeUUID), peer.identity.generation.value == generation,
              peer.certificateSHA256 == target.serverSHA256, peer.authorityCertificateSHA256 == target.authoritySHA256,
              peer.notValidBeforeMilliseconds <= now, now < peer.notValidAfterMilliseconds,
              try state.dialTarget(for: scope) == target else { throw ClusterEnrolledLinkError.unauthorizedPeer }
        let request = Request(nonce: UUID(), release: HostwrightIdentity.version, scope: scope)
        let payload = try ControlPlaneCanonicalJSON.encode(request)
        let audit = ClusterExecutionWireAudit(recorder: auditRecorder, subject: scope.controlNodeUUID.uuidString.lowercased(), side: .control)
        try await ClusterExecutionWireAudit.run(audit, request: request.audit(payload: payload), beginning: "issued") {
            let bytes = try await ClusterEnrolledHeartbeat.readRestoreInventory(
                payload, on: link, controlIdentity: adapter.localIdentity,
                restoredEpoch: ClusterMembershipEpoch(epoch), timeout: .seconds(5)
            )
            let reply = try Reply.decode(bytes)
            guard reply.nonce == request.nonce, reply.release == request.release,
                  try state.dialTarget(for: scope) == target else { throw ClusterEnrolledLinkError.unauthorizedPeer }
            try Task.checkCancellation()
            try state.record(reply.page, expected: scope, authenticatedWorker: .init(
                clusterUUID: scope.clusterUUID, nodeUUID: scope.workerNodeUUID, certificateGeneration: target.authorityGeneration,
                authoritySHA256: peer.authorityCertificateSHA256, presentedLeaf: .server(peer.certificateSHA256)
            ))
        } outcome: { _ in "verified" }
    }

    func reply(
        to bytes: Data, on session: ClusterLinkWorkerSession, credential: ClusterWorkerMembershipRepository.Credential
    ) async throws -> Data {
        let request = try Request.decode(bytes)
        guard request.release == HostwrightIdentity.version else { throw ClusterNodeSessionError.versionSkew }
        try await requireControl(session, credential: credential)
        let audit = ClusterExecutionWireAudit(recorder: auditRecorder, subject: credential.controlNodeUUID.uuidString.lowercased(), side: .worker)
        let reply = try await ClusterExecutionWireAudit.run(audit, request: request.audit(payload: bytes), beginning: "accepted") {
            try await requireControl(session, credential: credential)
            let page = try workerState.page(for: request.scope, credential: credential)
            try Task.checkCancellation()
            try await requireControl(session, credential: credential)
            let reply = try ControlPlaneCanonicalJSON.encode(Reply(nonce: request.nonce, release: HostwrightIdentity.version, page: page))
            guard reply.count <= Self.maximumReplyBytes else { throw ClusterRestoreInventoryError.invalidPage }
            return reply
        } outcome: { _ in "observed" }
        try Task.checkCancellation()
        try await requireControl(session, credential: credential)
        return reply
    }

    private func requireControl(
        _ session: ClusterLinkWorkerSession, credential: ClusterWorkerMembershipRepository.Credential
    ) async throws {
        let now = try ClusterEnrolledLinkHandshake.milliseconds()
        let authenticated = try await session.verifiedControlPeerAndHandoff(nowMilliseconds: now)
        let peer = authenticated.peer
        guard peer.identity.role == .nodeAgentClient, peer.identity.clusterID == ClusterID(uuid: credential.clusterUUID),
              peer.identity.nodeID == ClusterNodeID(uuid: credential.controlNodeUUID),
              peer.identity.generation.value == UInt64(exactly: credential.generation),
              peer.authorityCertificateSHA256 == credential.authoritySHA256,
              peer.notValidBeforeMilliseconds <= now, now < peer.notValidAfterMilliseconds else {
            throw ClusterEnrolledLinkError.unauthorizedPeer
        }
    }

    private static func decode<Value: Codable>(_ type: Value.Type, bytes: Data, limit: Int) throws -> Value {
        guard (1...limit).contains(bytes.count) else { throw ClusterRestoreInventoryError.invalidPage }
        let value = try JSONDecoder().decode(type, from: bytes)
        guard try ControlPlaneCanonicalJSON.encode(value) == bytes else { throw ClusterRestoreInventoryError.invalidPage }
        return value
    }
}
