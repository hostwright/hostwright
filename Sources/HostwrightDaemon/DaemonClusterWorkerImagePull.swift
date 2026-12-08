import CryptoKit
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
    let audit: (any ControlSecurityAuditRecording)?

    private struct Receipt: Encodable {
        let nodeUUID: UUID
        let operationUUID: UUID
        let lock: RuntimeImageDigestLock
    }

    func run(
        _ options: ImageCLIOptions, worker: UUID, subject: String, authorize: @escaping @Sendable () throws -> Void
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
        try Self.record(request, subject: subject, side: .control, outcome: .issued, audit: audit)
        let lock: RuntimeImageDigestLock
        do {
            lock = try await link.session.prepareImage(request, timeout: ClusterWorkerImagePullRequest.timeout) {
                guard links.link(for: worker)?.id == link.id else { throw unavailable }
                try verifyAuthority()
            }
            guard try links.recordIfCurrent(link, {
                try link.session.requireUnfenced()
                try verifyAuthority()
                try store.events.recordClusterImagePrepared(
                    operation: request.requestUUID, worker: worker, recordedBy: authority.controlNodeUUID
                )
                try Self.record(request, subject: subject, side: .control, outcome: .prepared, audit: audit)
            }) else { throw unavailable }
            guard try links.recordIfCurrent(link, requiring: [link], verifyAuthority) else { throw unavailable }
        } catch {
            try Self.record(request, subject: subject, side: .control, outcome: .unconfirmed, audit: audit)
            throw error
        }
        let receipt = Receipt(nodeUUID: worker, operationUUID: request.requestUUID, lock: lock)
        if options.output == .json {
            let json = String(decoding: try ControlPlaneCanonicalJSON.encode(receipt), as: UTF8.self)
            return CLIRunResult(standardOutput: json + "\n")
        }
        return CLIRunResult(standardOutput: "Prepared \(lock.resolvedReference) on worker \(worker.uuidString.lowercased()).\n")
    }

    static func prepare(
        _ request: ClusterWorkerImagePullRequest, control: UUID, events: EventLedger, audit: any ControlSecurityAuditRecording,
        authorize: () throws -> Void, pull: () async throws -> RuntimeImageDigestLock
    ) async throws -> RuntimeImageDigestLock {
        let subject = control.uuidString.lowercased()
        try authorize()
        try record(request, subject: subject, side: .worker, outcome: .accepted, audit: audit)
        do {
            try authorize()
            let lock = try await pull()
            try request.requireMatching(lock)
            try authorize()
            try record(request, subject: subject, side: .worker, outcome: .prepared, audit: audit)
            try authorize()
            try events.recordClusterImagePrepared(operation: request.requestUUID, worker: request.nodeUUID, recordedBy: request.nodeUUID)
            return lock
        } catch {
            try record(request, subject: subject, side: .worker, outcome: .unconfirmed, audit: audit)
            throw error
        }
    }

    private enum Side: String { case control, worker }
    private enum Outcome: String { case issued, accepted, prepared, unconfirmed }

    private static func record(
        _ request: ClusterWorkerImagePullRequest, subject: String, side: Side, outcome: Outcome,
        audit: (any ControlSecurityAuditRecording)?
    ) throws {
        guard let audit else { return }
        let operation = request.requestUUID.uuidString.lowercased()
        let target = request.nodeUUID.uuidString.lowercased()
        let digest = SHA256.hash(data: try ControlPlaneCanonicalJSON.encode(request)).map { String(format: "%02x", $0) }.joined()
        try audit.record(.init(subjectID: subject, requestID: operation, target: "cluster.node.\(target)", action: .operation,
            outcome: outcome.rawValue, reasonCode: "cluster.image.pull.\(outcome.rawValue)", operationRef: operation, payloadDigest: "sha256:\(digest)",
            deduplicationKey: "cluster:image-pull:\(side.rawValue):\(operation):\(outcome.rawValue)"))
    }
}
