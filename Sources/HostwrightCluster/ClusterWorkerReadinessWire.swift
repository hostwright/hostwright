import Foundation
import HostwrightControlPlane
import HostwrightCore
import HostwrightState

package struct ClusterWorkerReadinessDelivery: Codable, Sendable {
    package let requestUUID: UUID
    package let targetNodeUUID: UUID
    package let operationUUID: UUID
    package let binding: ClusterAssignmentBinding
    package let controlRelease: String
    package let facts: [ClusterDependencyFact]

    package init(
        targetNodeUUID: UUID, operationUUID: UUID, binding: ClusterAssignmentBinding,
        facts: [ClusterDependencyFact], controlRelease: String = HostwrightIdentity.version
    ) {
        requestUUID = UUID()
        self.targetNodeUUID = targetNodeUUID
        self.operationUUID = operationUUID
        self.binding = binding
        self.controlRelease = controlRelease
        self.facts = facts
    }

    fileprivate func validate() throws {
        guard (1...256).contains(facts.count), Set(facts.map(\.target)).count == facts.count,
              facts.allSatisfy({ $0.clusterOperationUUID == operationUUID &&
                  $0.target.projectUUID == binding.projectUUID && $0.target.nodeUUID != targetNodeUUID }) else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        try ClusterNodeSessionMode(localRelease: HostwrightIdentity.version, peerRelease: controlRelease).require(.assignment)
        for fact in facts { try fact.requireValid() }
    }
}

enum ClusterWorkerReadinessWire {
    static let marker = Data([48])
    private static let maximumRequestBytes = 262_144
    private static let maximumReplyBytes = 128

    typealias Handler = @Sendable (ClusterWorkerReadinessDelivery, ClusterSessionHandoff) async throws -> Void

    struct Acknowledgment: Encodable {
        let requestUUID: UUID
        let clusterOperationUUID: UUID

        init(_ request: ClusterWorkerReadinessDelivery) {
            requestUUID = request.requestUUID
            clusterOperationUUID = request.operationUUID
        }
    }

    static func send(_ request: ClusterWorkerReadinessDelivery, on stream: ClusterQUICStream) async throws {
        try request.validate()
        try await stream.sendFrame(marker, maximumPayloadBytes: 1)
        try await stream.sendFrame(ControlPlaneCanonicalJSON.encode(request), maximumPayloadBytes: maximumRequestBytes)
        try await stream.finishSending()
        let acknowledgment = try ControlPlaneCanonicalJSON.encode(Acknowledgment(request))
        guard try await stream.receiveFrame(maximumPayloadBytes: maximumReplyBytes) == acknowledgment,
              try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
    }

    static func serve(on stream: ClusterQUICStream, session: ClusterLinkWorkerSession, handler: Handler) async throws {
        _ = try await session.verifiedHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: maximumRequestBytes),
              try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        let request = try JSONDecoder().decode(ClusterWorkerReadinessDelivery.self, from: bytes)
        try request.validate()
        guard try ControlPlaneCanonicalJSON.encode(request) == bytes else { throw ClusterEnrolledLinkError.invalidHandshake }
        let handoff = try await session.verifiedHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        try await handler(request, handoff)
        _ = try await session.verifiedHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        try await stream.sendFrame(ControlPlaneCanonicalJSON.encode(Acknowledgment(request)), maximumPayloadBytes: maximumReplyBytes)
        try await stream.finishSending()
    }
}
