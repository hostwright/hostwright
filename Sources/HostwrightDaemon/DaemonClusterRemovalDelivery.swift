import Foundation
import HostwrightCluster
import HostwrightControlPlane
import HostwrightState

struct DaemonClusterRemovalDelivery: Sendable {
    typealias ProofCommit = @Sendable (ClusterRunRemovalProof, String) throws -> Void
    typealias Send = @Sendable (ClusterWorkerRemovalIntent, [ClusterRunRemovalProof.Reference], ProofCommit?) async throws -> Void

    private let removals: ClusterWorkerRemovalRepository
    private let runs: ClusterControlRunJournal
    private let links: DaemonClusterControlLinks
    private let send: Send
    private let auditRecorder: (any ControlSecurityAuditRecording)?

    init(store: SQLiteStateStore, links: DaemonClusterControlLinks,
         auditRecorder: (any ControlSecurityAuditRecording)? = nil, send: @escaping Send) {
        removals = ClusterWorkerRemovalRepository(store: store)
        runs = ClusterControlRunJournal(store: store)
        self.links = links
        self.send = send
        self.auditRecorder = auditRecorder
    }

    init(store: SQLiteStateStore, links: DaemonClusterControlLinks, enrollment: ClusterEnrollmentAuthority,
         auditRecorder: (any ControlSecurityAuditRecording)?) {
        let repository = ClusterWorkerRemovalRepository(store: store)
        let endpoints = ClusterWorkerEndpointRepository(store: store)
        self.init(store: store, links: links, auditRecorder: auditRecorder) { intent, references, commit in
            try await DaemonClusterHeartbeats.deliverRevokedRemoval(intent, enrollment: enrollment, repository: repository,
                endpoints: endpoints, runReferences: references, commitRunProof: commit, auditRecorder: auditRecorder)
        }
    }

    func deliver(_ intent: ClusterWorkerRemovalIntent, on link: DaemonClusterControlLinks.Link? = nil) async throws {
        defer { link?.session.cancel() }
        guard links.beginRemovalDelivery(intent.id) else { return }
        defer { links.endRemovalDelivery(intent.id) }
        try Task.checkCancellation()
        if try removals.deliveryRecorded(intent) { return }

        if let references = try runs.runRemovalReferences(intent) {
            link?.session.cancel()
            try await send(intent, references) { proof, leaf in
                try runs.finishRemovedRuns(proof, removal: intent, authenticatedServerSHA256: leaf)
            }
        } else if let link {
            do {
                try await link.session.removeWorker(intent, timeout: .seconds(4), recorder: auditRecorder)
            } catch {
                try Task.checkCancellation()
                try await send(intent, [], nil)
            }
        } else {
            try await send(intent, [], nil)
        }
        try removals.recordDelivery(intent)
    }

    func recoverOne(after cursor: UUID?, now: Date = Date()) async throws -> UUID? {
        guard let intent = try removals.undeliveredRemovals(after: cursor, limit: 1, now: now).first else { return nil }
        do {
            try await deliver(intent)
        } catch {
            try Task.checkCancellation()
        }
        return intent.workerUUID
    }

    func run() async {
        var cursor: UUID?
        while !Task.isCancelled {
            do {
                cursor = try await recoverOne(after: cursor)
            } catch {
                cursor = nil
            }
            do { try await Task.sleep(for: .seconds(15)) }
            catch { return }
        }
    }
}
