import Foundation
import HostwrightCluster
import HostwrightControlPlane
import HostwrightCore
import HostwrightState

struct DaemonClusterRemoteEvents: Sendable {
    static let maximumRequestBytes = ClusterEnrolledHeartbeat.maximumEventRequestBytes
    static let maximumReplyBytes = ClusterEnrolledHeartbeat.maximumEventReplyBytes

    struct Request: Codable, Equatable, Sendable {
        private static let label = "hostwright-cluster-events-request-v1"
        private let protocolLabel: String
        let requestUUID: UUID
        let nodeUUID: UUID
        let controlNodeUUID: UUID
        let controlRelease: String
        let sessionEpoch: UInt64
        let certificateGeneration: Int64
        let certificateSHA256: String
        let after: String?

        init(
            nodeUUID: UUID, controlNodeUUID: UUID, sessionEpoch: UInt64, certificateGeneration: Int64,
            certificateSHA256: String, after: String?, controlRelease: String = HostwrightIdentity.version
        ) throws {
            protocolLabel = Self.label
            requestUUID = UUID()
            self.nodeUUID = nodeUUID
            self.controlNodeUUID = controlNodeUUID
            self.controlRelease = controlRelease
            self.sessionEpoch = sessionEpoch
            self.certificateGeneration = certificateGeneration
            self.certificateSHA256 = certificateSHA256
            self.after = after
            try validate()
        }

        func encode() throws -> Data {
            let bytes = Data([ClusterEnrolledHeartbeat.eventRequestMarker]) + (try ControlPlaneCanonicalJSON.encode(self))
            guard bytes.count <= DaemonClusterRemoteEvents.maximumRequestBytes else { throw ClusterRemoteEventError.invalidPage }
            return bytes
        }

        static func decode(_ bytes: Data) throws -> Self {
            guard bytes.first == ClusterEnrolledHeartbeat.eventRequestMarker, bytes.count <= DaemonClusterRemoteEvents.maximumRequestBytes,
                  let request = try? JSONDecoder().decode(Self.self, from: Data(bytes.dropFirst())),
                  try request.encode() == bytes else { throw ClusterRemoteEventError.invalidPage }
            try request.validate()
            return request
        }

        func requireWorkerLeaf(generation: Int64, sha256: String) throws {
            guard certificateGeneration == generation, certificateSHA256 == sha256 else {
                throw ClusterRemoteEventError.unauthorizedNode
            }
        }

        private func validate() throws {
            guard protocolLabel == Self.label, nodeUUID != controlNodeUUID, sessionEpoch > 0, certificateGeneration > 0,
                  certificateSHA256.wholeMatch(of: /[0-9a-f]{64}/) != nil else { throw ClusterRemoteEventError.invalidPage }
            try ClusterNodeSessionMode(localRelease: HostwrightIdentity.version, peerRelease: controlRelease).require(.events)
            _ = try after.map(HostwrightEventCursor.init(token:))
        }
    }

    struct Reply: Codable, Sendable {
        enum Payload: Codable, Equatable, Sendable {
            case page(ClusterRemoteEventPage)
            case cursorIntegrityMismatch
        }

        private static let label = "hostwright-cluster-events-reply-v1"
        private let protocolLabel: String
        private let request: Request
        private let workerRelease: String
        let payload: Payload

        init(request: Request, payload: Payload, workerRelease: String = HostwrightIdentity.version) {
            protocolLabel = Self.label
            self.request = request
            self.workerRelease = workerRelease
            self.payload = payload
        }

        func encode() throws -> Data {
            let bytes = try ControlPlaneCanonicalJSON.encode(self)
            guard bytes.count <= DaemonClusterRemoteEvents.maximumReplyBytes else { throw ClusterRemoteEventError.invalidPage }
            return bytes
        }

        static func decode(_ bytes: Data, for request: Request, worker: ClusterCertificatePeer, release: String? = nil) throws -> Self {
            guard worker.identity.role == .nodeAgentServer, worker.identity.nodeID == ClusterNodeID(uuid: request.nodeUUID),
                  let generation = Int64(exactly: worker.identity.generation.value) else {
                throw ClusterRemoteEventError.unauthorizedNode
            }
            try request.requireWorkerLeaf(generation: generation, sha256: worker.certificateSHA256)
            guard bytes.count <= DaemonClusterRemoteEvents.maximumReplyBytes,
                  let reply = try? JSONDecoder().decode(Self.self, from: bytes), reply.protocolLabel == Self.label,
                  reply.request == request, release == nil || reply.workerRelease == release, try reply.encode() == bytes else {
                throw ClusterRemoteEventError.invalidPage
            }
            try ClusterNodeSessionMode(localRelease: HostwrightIdentity.version, peerRelease: reply.workerRelease).require(.events)
            if case .page(let page) = reply.payload {
                guard page.nodeUUID == request.nodeUUID, page.requestedCursor == request.after,
                      try ControlPlaneCanonicalJSON.encode(page).count <= ClusterRemoteEventPage.maximumEncodedBytes else {
                    throw ClusterRemoteEventError.invalidPage
                }
            }
            return reply
        }
    }

    let store: SQLiteStateStore
    let links: DaemonClusterControlLinks

    func collect(_ link: DaemonClusterControlLinks.Link, release: String? = nil) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        let worker = link.session.worker
        let authority = link.authority
        let node = link.target.nodeUUID
        try requireCurrent(link, worker: worker)
        let repository = ClusterRemoteEventRepository(store: store)
        let leaf = worker.certificateSHA256
        let cursor = try repository.cursor(node: node, authority: authority, serverSHA256: leaf)
        let request = try Request(
            nodeUUID: node, controlNodeUUID: authority.controlNodeUUID, sessionEpoch: link.session.authorityEpoch,
            certificateGeneration: authority.authorityGeneration, certificateSHA256: leaf, after: cursor
        )
        let now = ContinuousClock.now
        guard now < deadline else { throw ClusterQUICLinkError.timedOut }
        let response = try await link.session.exchangeEvents(
            request.encode(), timeout: now.duration(to: deadline), maximumReplyBytes: Self.maximumReplyBytes
        )
        let reply = try Reply.decode(response, for: request, worker: worker, release: release)
        try requireCurrent(link, worker: worker)
        let recorded = try links.recordIfCurrent(link) {
            try Task.checkCancellation()
            try link.session.requireEventAccess()
            guard ContinuousClock.now < deadline else { throw ClusterQUICLinkError.timedOut }
            do {
                switch reply.payload {
                case .cursorIntegrityMismatch:
                    throw ClusterRemoteEventError.eventDigestMismatch
                case .page(let page):
                    try repository.receive(page, node: node, authority: authority, serverSHA256: leaf)
                }
            } catch let error as ClusterRemoteEventError where error == .eventDigestMismatch || error == .eventConflict {
                try repository.recordIntegrityMismatch(node: node, expectedCursor: cursor, authority: authority, serverSHA256: leaf)
                throw error
            }
        }
        guard recorded else { throw ClusterRemoteEventError.unauthorizedNode }
    }

    static func serve(
        _ bytes: Data, session: ClusterLinkWorkerSession, store: SQLiteStateStore,
        credential: ClusterWorkerMembershipRepository.Credential
    ) async throws -> Data {
        let request = try Request.decode(bytes)
        try request.requireWorkerLeaf(generation: credential.generation, sha256: credential.serverSHA256)
        func requireCurrentWorker() async throws {
            try Task.checkCancellation()
            let verified = try await session.verifiedControlPeerAndHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
            guard request.nodeUUID == credential.nodeUUID, request.controlNodeUUID == credential.controlNodeUUID,
                  request.sessionEpoch == verified.handoff.membershipEpoch.value,
                  verified.peer.identity.clusterID == ClusterID(uuid: credential.clusterUUID),
                  verified.peer.identity.nodeID == ClusterNodeID(uuid: credential.controlNodeUUID),
                  verified.peer.authorityCertificateSHA256 == credential.authoritySHA256,
                  try ClusterWorkerMembershipRepository(store: store).workerCredential() == credential else {
                throw ClusterRemoteEventError.unauthorizedNode
            }
        }

        try await requireCurrentWorker()
        let payload: Reply.Payload
        do {
            payload = .page(try ClusterRemoteEventPage.readWorker(store: store, node: request.nodeUUID, after: request.after))
        } catch HostwrightEventStreamError.cursorIntegrityMismatch, ClusterRemoteEventError.eventDigestMismatch {
            payload = .cursorIntegrityMismatch
        }
        try await requireCurrentWorker()
        return try Reply(request: request, payload: payload).encode()
    }

    private func requireCurrent(_ link: DaemonClusterControlLinks.Link, worker: ClusterCertificatePeer) throws {
        try Task.checkCancellation()
        let node = link.target.nodeUUID
        let authority = link.authority
        let now = try ClusterEnrolledLinkHandshake.milliseconds()
        guard links.link(for: node)?.id == link.id, worker.identity.role == .nodeAgentServer,
              worker.identity.clusterID == ClusterID(uuid: authority.clusterUUID), worker.identity.nodeID == ClusterNodeID(uuid: node),
              worker.authorityCertificateSHA256 == authority.authoritySHA256, worker.certificateSHA256 == link.target.serverSHA256,
              Int64(exactly: worker.identity.generation.value) == authority.authorityGeneration,
              Int64(exactly: link.session.authorityEpoch) == authority.membershipEpoch,
              worker.notValidBeforeMilliseconds <= now, now < worker.notValidAfterMilliseconds else {
            throw ClusterRemoteEventError.unauthorizedNode
        }
    }
}
