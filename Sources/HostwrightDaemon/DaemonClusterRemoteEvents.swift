import Foundation
import HostwrightCluster
import HostwrightObservability
import HostwrightState

struct DaemonClusterRemoteEvents: Sendable {
    private static let maximumPagesPerPass = 4
    let store: SQLiteStateStore
    let links: DaemonClusterControlLinks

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
            let reply = try await link.session.collectEvents(.init(targetNodeUUID: node, after: cursor), timeout: timeout)
            try accept(reply, after: cursor, from: link, deadline: deadline)
            guard case .page(let page) = reply, page.moreAvailable else { return }
            cursor = page.nextCursor
        }
    }

    func accept(_ reply: ClusterWorkerEventsReply, after cursor: String?, from link: DaemonClusterControlLinks.Link,
                deadline: ContinuousClock.Instant) throws {
        let repository = ClusterRemoteEventRepository(store: store)
        let node = link.target.nodeUUID
        let leaf = link.session.worker.certificateSHA256
        let operation = ClusterOperationContext(clusterOperationUUID: link.session.clusterOperationUUID)
        let recorded = try links.recordIfCurrent(link, requiring: [link]) {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw ClusterQUICLinkError.timedOut }
            guard leaf == link.target.serverSHA256 else { throw ClusterRemoteEventError.unauthorizedNode }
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
}
