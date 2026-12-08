import Foundation
import HostwrightCluster
import HostwrightObservability
import HostwrightState
import Synchronization

final class DaemonClusterControlLinks: Sendable {
    struct Link: Sendable {
        let id = UUID()
        let target: ClusterWorkerEndpointRepository.Endpoint
        let authority: ClusterWorkerRemovalAuthority
        let session: ClusterEnrolledHeartbeat.ControlSession
        let events: EventLedger?

        init(target: ClusterWorkerEndpointRepository.Endpoint, authority: ClusterWorkerRemovalAuthority,
             session: ClusterEnrolledHeartbeat.ControlSession, events: EventLedger? = nil) {
            self.target = target
            self.authority = authority
            self.session = session
            self.events = events
        }
    }

    private let links = Mutex<[UUID: Link]>([:])

    private let removalDeliveries = Mutex<Set<UUID>>([])

    func beginRemovalDelivery(_ operation: UUID) -> Bool {
        removalDeliveries.withLock { $0.insert(operation).inserted }
    }

    func endRemovalDelivery(_ operation: UUID) {
        _ = removalDeliveries.withLock { $0.remove(operation) }
    }

    func link(for node: UUID) -> Link? { links.withLock { $0[node] } }

    func snapshot() -> [Link] {
        links.withLock { $0.values.sorted { $0.target.nodeUUID.uuidString < $1.target.nodeUUID.uuidString } }
    }

    func areCurrent(_ candidates: [Link]) -> Bool {
        links.withLock { Self.areCurrent(candidates, in: $0) }
    }

    @discardableResult
    func recordIfCurrent(_ link: Link? = nil, requiring participants: [Link] = [], _ record: () throws -> Void) rethrows -> Bool {
        try links.withLock { current in
            if let link, current[link.target.nodeUUID]?.id != link.id { return false }
            guard Self.areCurrent(participants, in: current) else { return false }
            try record()
            return true
        }
    }

    func recordWhileSourceAbsent<Result>(
        _ source: UUID, requiring participants: [Link], _ record: () throws -> Result
    ) rethrows -> Result? {
        try links.withLock { current in
            guard current[source] == nil, Self.areCurrent(participants, in: current) else { return nil }
            return try record()
        }
    }

    private static func areCurrent(_ candidates: [Link], in current: [UUID: Link]) -> Bool {
        candidates.allSatisfy { link in
            current[link.target.nodeUUID]?.id == link.id && (try? link.session.requireUnfenced()) != nil
        }
    }

    func register(_ link: Link, repository: ClusterWorkerRemovalRepository, acceptReport: () throws -> Void = {}) throws {
        let discarded = try links.withLock { active in
            try Task.checkCancellation()
            try repository.requireActiveWorker(
                link.target.nodeUUID, authority: link.authority, presentedLeaf: .server(link.session.worker.certificateSHA256)
            )
            try acceptReport()
            let previous = active.updateValue(link, forKey: link.target.nodeUUID)
            if let previous {
                previous.session.fence()
                record(.linkDisconnected, for: previous)
            }
            record(.linkConnected, for: link)
            return previous
        }
        discarded?.session.cancel()
    }

    func discard(_ link: Link) {
        let discarded = links.withLock { active -> Link? in
            guard active[link.target.nodeUUID]?.id == link.id else { return nil }
            link.session.fence()
            record(.linkDisconnected, for: link)
            return active.removeValue(forKey: link.target.nodeUUID)
        }
        discarded?.session.cancel()
    }

    func discardAbsent(_ observed: Set<UUID>) {
        let discarded = links.withLock { active in
            Set(active.keys).subtracting(observed).compactMap { node -> Link? in
                guard let link = active.removeValue(forKey: node) else { return nil }
                link.session.fence()
                record(.linkDisconnected, for: link)
                return link
            }
        }
        for link in discarded { link.session.cancel() }
    }

    func revoke(
        _ node: UUID, authority: ClusterWorkerRemovalAuthority, operation: UUID,
        repository: ClusterWorkerRemovalRepository
    ) throws -> (ClusterWorkerRemovalIntent, Link?) {
        try links.withLock { active in
            let intent = try repository.revokeWorker(node, authority: authority, operationUUID: operation)
            let link = active.removeValue(forKey: node)
            if let link {
                link.session.fence()
                record(.linkDisconnected, for: link)
            }
            return (intent, link)
        }
    }

    private func record(_ kind: ClusterEventKind, for link: Link) {
        guard let events = link.events else { return }
        let bytes = kind == .linkDisconnected ? link.session.takeRemainingPayloadBytes() : nil
        try? events.appendClusterEvent(
            kind, operation: .init(clusterOperationUUID: link.session.clusterOperationUUID), nodeUUID: link.target.nodeUUID,
            link: bytes.map { ClusterLinkMeasurement(bytesTransferred: $0) }
        )
    }
}
