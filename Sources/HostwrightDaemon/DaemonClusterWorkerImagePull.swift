import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightControlPlane
import HostwrightCore
import HostwrightRuntime
import HostwrightState

struct DaemonClusterWorkerImagePull: Sendable {
    let store: SQLiteStateStore
    let links: DaemonClusterControlLinks

    private struct Receipt: Encodable {
        let nodeUUID: UUID
        let operationUUID: UUID
        let lock: RuntimeImageDigestLock
    }

    func run(
        _ options: ImageCLIOptions, worker: UUID, authorize: @escaping @Sendable () throws -> Void
    ) async throws -> CLIRunResult {
        try authorize()
        let membership = ClusterWorkerRemovalRepository(store: store)
        let unavailable = HostwrightDiagnostic(code: .daemonUnavailable, message: "The authorized worker has no current image preparation link.")
        guard let identifier = options.clusterNodeIdentifier, case .pull(let reference, _, _, let platform, _) = options.action,
              let authority = try membership.controlAuthority(), let link = links.link(for: worker), link.authority == authority else {
            throw unavailable
        }
        let leaf = link.session.worker.certificateSHA256
        let verifyAuthority: @Sendable () throws -> Void = {
            try Task.checkCancellation()
            try authorize()
            guard try membership.workerUUID(nameOrUUID: identifier) == worker else { throw unavailable }
            try membership.requireActiveWorker(worker, authority: authority, presentedLeaf: .server(leaf))
        }
        let request = try ClusterWorkerImagePullRequest(nodeUUID: worker, reference: reference,
            platform: platform ?? "linux/arm64", provider: options.runtimeProvider)
        let lock = try await link.session.prepareImage(request, timeout: ClusterWorkerImagePullRequest.timeout) {
            guard links.link(for: worker)?.id == link.id else { throw unavailable }
            try verifyAuthority()
        }
        guard try links.recordIfCurrent(link, {
            try link.session.requireUnfenced()
            try verifyAuthority()
            try store.events.recordClusterImagePrepared(
                operation: request.requestUUID, worker: worker, recordedBy: authority.controlNodeUUID
            )
        }) else { throw unavailable }
        let receipt = Receipt(nodeUUID: worker, operationUUID: request.requestUUID, lock: lock)
        if options.output == .json {
            let json = String(decoding: try ControlPlaneCanonicalJSON.encode(receipt), as: UTF8.self)
            return CLIRunResult(standardOutput: json + "\n")
        }
        return CLIRunResult(standardOutput: "Prepared \(lock.resolvedReference) on worker \(worker.uuidString.lowercased()).\n")
    }
}
