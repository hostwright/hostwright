import Foundation
import HostwrightControlPlane
import HostwrightCore
import HostwrightRuntime
import HostwrightState

package struct ClusterWorkerImagePullRequest: Codable, Equatable, Sendable {
    package static let timeout = Duration.seconds(90)

    package let requestUUID: UUID
    package let nodeUUID: UUID
    package let reference: String
    package let platform: String
    package let provider: RuntimeProviderSelection
    package let controlRelease: String

    package init(nodeUUID: UUID, reference: String, platform: String, provider: RuntimeProviderSelection) throws {
        requestUUID = UUID()
        self.nodeUUID = nodeUUID
        self.reference = reference
        self.platform = platform
        self.provider = provider
        controlRelease = HostwrightIdentity.version
        try validate()
    }

    package static func pinnedDigest(for reference: String) throws -> String {
        let reference = try RuntimeImageLifecycleContract.validatedReference(reference)
        let parts = reference.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty else { throw RuntimeImageDigestLockError.invalidReference }
        return try RuntimeImageLifecycleContract.validatedDigest(String(parts[1]))
    }

    package func requireMatching(_ lock: RuntimeImageDigestLock) throws {
        let target = try RuntimeImageLifecycleContract.parsedPlatform(platform)
        guard lock.nodeUUID == nodeUUID, lock.requestedReference == reference,
              lock.descriptorDigest == (try Self.pinnedDigest(for: reference)), lock.operatingSystem == target.operatingSystem,
              lock.architecture == target.architecture, provider.explicitProviderID.map({ $0 == lock.providerID }) ?? true else {
            throw RuntimeImageDigestLockError.evidenceMismatch
        }
    }

    fileprivate func validate() throws {
        try ClusterNodeSessionMode(localRelease: HostwrightIdentity.version, peerRelease: controlRelease).require(.assignment)
        _ = try Self.pinnedDigest(for: reference)
        _ = try RuntimeImageLifecycleContract.parsedPlatform(platform)
    }
}

enum ClusterWorkerImagePullWire {
    static let selector = ClusterOperationSelector.imagePreparation
    private static let maximumBytes = 8_192

    typealias Handler = @Sendable (
        ClusterWorkerImagePullRequest, ClusterSessionHandoff, @escaping @Sendable () throws -> Void
    ) async throws -> RuntimeImageDigestLock

    struct Reply: Codable {
        let requestUUID: UUID
        let lock: RuntimeImageDigestLock
    }

    static func send(
        _ request: ClusterWorkerImagePullRequest, on stream: ClusterQUICStream, authorize: @Sendable () throws -> Void
    ) async throws -> RuntimeImageDigestLock {
        try request.validate()
        let requestBytes = try ControlPlaneCanonicalJSON.encode(request)
        try authorize()
        try await stream.sendFrame(requestBytes, maximumPayloadBytes: maximumBytes)
        try await stream.finishSending()
        guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: maximumBytes),
              try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        let reply = try decodeReply(bytes)
        guard reply.requestUUID == request.requestUUID else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        try request.requireMatching(reply.lock)
        try authorize()
        return reply.lock
    }

    static func decodeReply(_ bytes: Data) throws -> Reply {
        try ClusterCanonicalWireJSON.decode(Reply.self, from: bytes, limit: maximumBytes)
    }

    static func decodeRequest(_ bytes: Data) throws -> ClusterWorkerImagePullRequest {
        let request = try ClusterCanonicalWireJSON.decode(ClusterWorkerImagePullRequest.self, from: bytes, limit: maximumBytes)
        try request.validate()
        return request
    }

    static func decodeRequest(_ bytes: Data, selector: Data) throws -> ClusterWorkerImagePullRequest {
        let request = try decodeRequest(bytes)
        try Self.selector.requireOperation(request.requestUUID, in: selector)
        return request
    }

    static func serve(
        on stream: ClusterQUICStream, selector: Data, link: ClusterQUICLink, session: ClusterLinkWorkerSession, handler: Handler
    ) async throws {
        _ = try await session.verifiedHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        try await Self.selector.acknowledge(selector, on: stream)
        guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: maximumBytes),
              try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        let request = try decodeRequest(bytes, selector: selector)
        let now = try ClusterEnrolledLinkHandshake.milliseconds()
        let handoff = try await session.verifiedHandoff(nowMilliseconds: now)
        let requireLiveSession = try await session.handoffValidator(for: link, nowMilliseconds: now)
        let lock = try await handler(request, handoff, requireLiveSession)
        try request.requireMatching(lock)
        let response = try ControlPlaneCanonicalJSON.encode(Reply(requestUUID: request.requestUUID, lock: lock))
        _ = try await session.verifiedHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        try requireLiveSession()
        try await stream.sendFrame(response, maximumPayloadBytes: maximumBytes)
        try await stream.finishSending()
    }
}

extension ClusterEnrolledHeartbeat.ControlSession {
    package func prepareImage(
        _ request: ClusterWorkerImagePullRequest, timeout: Duration, authorize: @escaping @Sendable () throws -> Void
    ) async throws -> RuntimeImageDigestLock {
        guard worker.identity.nodeID == ClusterNodeID(uuid: request.nodeUUID) else {
            throw ClusterEnrolledLinkError.unauthorizedPeer
        }
        return try await withQUICTimeout(timeout) {
            let opened = try await openOperationStream(.imagePreparation, operation: request.requestUUID, authorize: authorize)
            defer { opened.stream.cancel() }
            return try await ClusterWorkerImagePullWire.send(request, on: opened.stream, authorize: opened.authorize)
        }
    }
}
