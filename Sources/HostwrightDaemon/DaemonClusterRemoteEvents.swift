import Foundation
import HostwrightCluster
import HostwrightControlPlane
import HostwrightObservability
import HostwrightState

struct DaemonClusterRemoteEvents: Sendable {
    private static let maximumPagesPerPass = 4
    let store: SQLiteStateStore
    let links: DaemonClusterControlLinks
    let auditRecorder: (any ControlSecurityAuditRecording)?

    init(store: SQLiteStateStore, links: DaemonClusterControlLinks, auditRecorder: (any ControlSecurityAuditRecording)? = nil) {
        self.store = store
        self.links = links
        self.auditRecorder = auditRecorder
    }

    static func workerPage(_ query: ClusterWorkerEventsQuery, store: SQLiteStateStore, operationUUID: UUID) throws -> ClusterWorkerEventsReply {
        let operation = ClusterOperationContext(clusterOperationUUID: operationUUID)
        let repository = ClusterRemoteEventRepository(store: store)
        do {
            let page = try ClusterRemoteEventPage.readWorker(store: store, node: query.targetNodeUUID, after: query.after)
            if page.retentionGap {
                try repository.recordWorkerNotice(.eventRetentionGap, node: query.targetNodeUUID, cursor: query.after, operation: operation)
            }
            return .page(page)
        } catch ClusterRemoteEventError.eventDigestMismatch, ClusterRemoteEventError.invalidEvent {
            try repository.recordWorkerNotice(.eventIntegrityMismatch, node: query.targetNodeUUID, cursor: query.after, operation: operation)
            return .cursorIntegrityMismatch
        }
    }

    func run() async {
        while !Task.isCancelled {
            let active = links.snapshot()
            for offset in stride(from: 0, to: active.count, by: 8) {
                guard !Task.isCancelled else { return }
                await withDiscardingTaskGroup { batch in
                    for link in active[offset..<min(offset + 8, active.count)] {
                        batch.addTask { try? await collect(link) }
                    }
                }
            }
            do { try await Task.sleep(for: .seconds(5)) }
            catch { return }
        }
    }

    func collect(_ link: DaemonClusterControlLinks.Link) async throws {
        try Task.checkCancellation()
        guard links.areCurrent([link]) else { throw ClusterRemoteEventError.unauthorizedNode }
        let node = link.target.nodeUUID
        let authority = link.authority
        let leaf = link.session.worker.certificateSHA256
        guard leaf == link.target.serverSHA256 else { throw ClusterRemoteEventError.unauthorizedNode }
        let repository = ClusterRemoteEventRepository(store: store)
        let deadline = ContinuousClock.now + .seconds(2)
        var cursor = try repository.cursor(node: node, authority: authority, serverSHA256: leaf)
        for pageIndex in 0..<Self.maximumPagesPerPass {
            try Task.checkCancellation()
            guard links.areCurrent([link]) else { throw ClusterRemoteEventError.unauthorizedNode }
            let timeout = ContinuousClock.now.duration(to: deadline)
            if timeout <= .zero {
                if pageIndex == 0 { throw ClusterQUICLinkError.timedOut }
                return
            }
            let query = ClusterWorkerEventsQuery(targetNodeUUID: node, after: cursor)
            let reply: ClusterWorkerEventsReply
            do {
                reply = try await link.session.collectEvents(query, timeout: timeout) {
                    guard links.areCurrent([link]) else { throw ClusterRemoteEventError.unauthorizedNode }
                    try requireEnrolledWorker(link)
                }
            } catch {
                try await failRead(query, from: link, error: error)
            }
            try await importPage(reply, query: query, from: link, deadline: deadline)
            guard case .page(let page) = reply, page.moreAvailable else { return }
            cursor = page.nextCursor
        }
    }

    func importPage(
        _ reply: ClusterWorkerEventsReply, query: ClusterWorkerEventsQuery, from link: DaemonClusterControlLinks.Link,
        deadline: ContinuousClock.Instant
    ) async throws {
        do {
            try accept(reply, after: query.after, from: link, deadline: deadline, query: query)
        } catch {
            try await failRead(query, from: link, error: error)
        }
    }

    private func failRead(
        _ query: ClusterWorkerEventsQuery, from link: DaemonClusterControlLinks.Link, error: any Error
    ) async throws -> Never {
        let recordUnconfirmed: @Sendable () throws -> Void = { [auditRecorder] in
            try Self.recordRead(query, operation: link.session.clusterOperationUUID, control: link.authority.controlNodeUUID,
                                side: .control, command: "event-read", outcome: "unconfirmed", recorder: auditRecorder)
        }
        if Task.isCancelled || error is CancellationError {
            try await ClusterExecutionWireAudit.recordTerminal(recordUnconfirmed)
            throw CancellationError()
        }
        try recordUnconfirmed()
        throw error
    }

    func accept(_ reply: ClusterWorkerEventsReply, after cursor: String?, from link: DaemonClusterControlLinks.Link,
                deadline: ContinuousClock.Instant, query: ClusterWorkerEventsQuery? = nil) throws {
        let repository = ClusterRemoteEventRepository(store: store)
        let node = link.target.nodeUUID
        let leaf = link.session.worker.certificateSHA256
        let operation = ClusterOperationContext(clusterOperationUUID: link.session.clusterOperationUUID)
        if let query {
            try Task.checkCancellation()
            guard links.areCurrent([link]) else { throw ClusterRemoteEventError.unauthorizedNode }
            guard ContinuousClock.now < deadline else { throw ClusterQUICLinkError.timedOut }
            try requireEnrolledWorker(link)
            guard query.targetNodeUUID == node, query.after == cursor else { throw ClusterRemoteEventError.cursorConflict }
            // The receipt describes the wire reply. Persisting it can verify a long audit
            // chain, so let heartbeats and revocation proceed while the append runs.
            try Self.recordPageExchange(reply, query: query, operation: operation.clusterOperationUUID,
                control: link.authority.controlNodeUUID, side: .control, recorder: auditRecorder)
            try link.session.requireUnfenced()
        }
        let recorded = try links.recordIfCurrent(link, requiring: [link]) {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw ClusterQUICLinkError.timedOut }
            try requireEnrolledWorker(link)
            try Task.checkCancellation()
            try link.session.requireUnfenced()
            guard ContinuousClock.now < deadline else { throw ClusterQUICLinkError.timedOut }
            do {
                switch reply {
                case .page(let page):
                    guard page.requestedCursor == cursor else { throw ClusterRemoteEventError.cursorConflict }
                    try repository.receive(page, node: node, authority: link.authority, serverSHA256: leaf, operation: operation)
                case .cursorIntegrityMismatch:
                    throw ClusterRemoteEventError.eventDigestMismatch
                }
            } catch let error as ClusterRemoteEventError where error == .eventDigestMismatch || error == .eventConflict {
                try repository.recordIntegrityMismatch(node: node, expectedCursor: cursor, authority: link.authority,
                                                       serverSHA256: leaf, operation: operation)
                throw error
            }
        }
        guard recorded else { throw ClusterRemoteEventError.unauthorizedNode }
    }

    private func requireEnrolledWorker(_ link: DaemonClusterControlLinks.Link) throws {
        let leaf = link.session.worker.certificateSHA256
        guard leaf == link.target.serverSHA256 else { throw ClusterRemoteEventError.unauthorizedNode }
        try ClusterWorkerRemovalRepository(store: store).requireActiveWorker(
            link.target.nodeUUID, authority: link.authority, presentedLeaf: .server(leaf)
        )
    }

    static func recordPageExchange(
        _ reply: ClusterWorkerEventsReply, query: ClusterWorkerEventsQuery, operation: UUID,
        control: UUID, side: ClusterExecutionWireAudit.Side, recorder: (any ControlSecurityAuditRecording)?
    ) throws {
        let command: String
        switch reply {
        case .page(let page) where page.retentionGap:
            command = "event-retention-gap"
        case .page(let page) where !page.events.isEmpty:
            command = "event-page"
        case .cursorIntegrityMismatch:
            command = "event-integrity-mismatch"
        case .page:
            return
        }
        try recordRead(query, operation: operation, control: control, side: side, command: command,
                       outcome: side == .worker ? "prepared" : "received", recorder: recorder)
    }

    private static func recordRead(
        _ query: ClusterWorkerEventsQuery, operation: UUID, control: UUID, side: ClusterExecutionWireAudit.Side,
        command: String, outcome: String, recorder: (any ControlSecurityAuditRecording)?
    ) throws {
        guard let recorder else { return }
        let audit = ClusterExecutionWireAudit(recorder: recorder, subject: control.uuidString.lowercased(), side: side)
        let request = ClusterExecutionWireAudit.Request(scope: .link, operation: operation, request: query.requestUUID,
            worker: query.targetNodeUUID, planSHA256: nil, command: command, payload: try ControlPlaneCanonicalJSON.encode(query))
        try audit.record(request, outcome: outcome)
    }
}
