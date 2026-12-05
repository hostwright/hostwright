import Foundation
import HostwrightCluster
import HostwrightState
import Synchronization

final class DaemonClusterControlLinks: Sendable {
    struct Link: Sendable {
        let id = UUID()
        let target: ClusterWorkerEndpointRepository.Endpoint
        let authority: ClusterWorkerRemovalAuthority
        let session: ClusterEnrolledHeartbeat.ControlSession
    }

    private let links = Mutex<[UUID: Link]>([:])

    func link(for node: UUID) -> Link? { links.withLock { $0[node] } }

    @discardableResult
    func recordForCurrent(_ link: Link, _ record: () throws -> Void) rethrows -> Bool {
        try links.withLock { current in
            guard current[link.target.nodeUUID]?.id == link.id else { return false }
            try record()
            return true
        }
    }

    func register(_ link: Link, repository: ClusterWorkerRemovalRepository) throws {
        let discarded = try links.withLock { active in
            try Task.checkCancellation()
            try repository.requireActiveWorker(
                link.target.nodeUUID, authority: link.authority, presentedLeaf: .server(link.session.worker.certificateSHA256)
            )
            let previous = active.updateValue(link, forKey: link.target.nodeUUID)
            previous?.session.fence()
            return previous
        }
        discarded?.session.cancel()
    }

    func discard(_ link: Link) {
        let discarded = links.withLock { active -> Link? in
            guard active[link.target.nodeUUID]?.id == link.id else { return nil }
            link.session.fence()
            return active.removeValue(forKey: link.target.nodeUUID)
        }
        discarded?.session.cancel()
    }

    func discardAbsent(_ observed: Set<UUID>) {
        let discarded = links.withLock { active in
            Set(active.keys).subtracting(observed).compactMap { node in
                let link = active.removeValue(forKey: node)
                link?.session.fence()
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
            link?.session.fence()
            return (intent, link)
        }
    }
}
