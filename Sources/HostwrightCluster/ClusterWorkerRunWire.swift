import Foundation
import HostwrightControlPlane
import HostwrightCore
import HostwrightRuntime
import HostwrightState

package struct ClusterWorkerRunRequest: Codable, Sendable {
    package static let maximumPlanBytes = 512 * 1_024
    package let requestUUID: UUID
    package let clusterUUID: UUID
    package let intent: ClusterWorkerRunIntent
    package let planJSON: String
    package let controlRelease: String
    package let freshManifest: String?

    package init(clusterUUID: UUID, intent: ClusterWorkerRunIntent, planJSON: String, freshManifest: String? = nil) throws {
        requestUUID = UUID()
        self.clusterUUID = clusterUUID
        self.intent = intent
        self.planJSON = planJSON
        controlRelease = HostwrightIdentity.version
        self.freshManifest = freshManifest
        try validate()
    }

    func validate() throws {
        try ClusterNodeSessionMode(localRelease: HostwrightIdentity.version, peerRelease: controlRelease).require(.assignment)
        try intent.validate()
        guard clusterUUID != intent.nodeUUID, clusterUUID != intent.operationUUID,
              (freshManifest != nil) == (intent.fresh == true),
              freshManifest.map({ (1...ClusterAssignmentRecoveryInputs.maximumManifestBytes).contains($0.utf8.count) }) ?? true,
              (2...Self.maximumPlanBytes).contains(planJSON.utf8.count) else { throw ClusterEnrolledLinkError.invalidHandshake }
    }
}

enum ClusterWorkerRunWire {
    static let selector = ClusterOperationSelector.runExecution
    static let timeout: Duration = .seconds(330)
    private static let requestLimit = ClusterLinkFrame.maximumPayloadBytes
    private static let replyLimit = 2_048

    typealias Handler = @Sendable (
        ClusterWorkerRunRequest, ClusterSessionHandoff, @escaping @Sendable () throws -> Void
    ) async throws -> ClusterWorkerRunJournal.Receipt?

    struct Reply: Codable {
        let requestUUID: UUID
        let operationUUID: UUID
        let nodePlanSHA256: String
        let receipt: ClusterWorkerRunJournal.Receipt?

        func validate(for request: ClusterWorkerRunRequest) throws {
            guard requestUUID == request.requestUUID, operationUUID == request.intent.operationUUID,
                  nodePlanSHA256 == request.intent.nodePlanSHA256 else { throw ClusterEnrolledLinkError.invalidHandshake }
            if let receipt {
                guard receipt.finishedAtMilliseconds > 0, receipt.absenceSHA256.wholeMatch(of: /[0-9a-f]{64}/) != nil else {
                    throw ClusterEnrolledLinkError.invalidHandshake
                }
                if let exit = receipt.exit {
                    guard exit.isValid, exit.initExit.operationID == operationUUID.uuidString.lowercased(),
                          exit.runtimeInstanceID != request.intent.ownership.resourceUUID else {
                        throw ClusterEnrolledLinkError.invalidHandshake
                    }
                }
            }
        }
    }

    static func send(
        _ request: ClusterWorkerRunRequest, audit: ClusterExecutionWireAudit?, authorize: () throws -> Void,
        open: () async throws -> ClusterOperationSelector.Opened
    ) async throws -> ClusterWorkerRunJournal.Receipt? {
        try request.validate()
        let bytes = try ControlPlaneCanonicalJSON.encode(request)
        guard bytes.count <= requestLimit else { throw ClusterEnrolledLinkError.invalidHandshake }
        try authorize()
        let receipt = try await ClusterExecutionWireAudit.run(audit, request: auditRequest(request, bytes: bytes), beginning: "issued") {
            let opened = try await open()
            let stream = opened.stream
            defer { stream.cancel() }
            try opened.authorize()
            try await stream.sendFrame(bytes, maximumPayloadBytes: requestLimit)
            try await stream.finishSending()
            guard let replyBytes = try await stream.receiveFrame(maximumPayloadBytes: replyLimit),
                  try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else { throw ClusterEnrolledLinkError.invalidHandshake }
            let reply = try decodeReply(replyBytes)
            try reply.validate(for: request)
            try opened.authorize()
            return reply.receipt
        } outcome: { outcome($0) }
        try authorize()
        return receipt
    }

    static func serve(on stream: ClusterQUICStream, header: Data, link: ClusterQUICLink, session: ClusterLinkWorkerSession,
                      recorder: (any ControlSecurityAuditRecording)?, handler: Handler) async throws {
        _ = try await session.verifiedHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        try await selector.acknowledge(header, on: stream)
        guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: requestLimit),
              try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else { throw ClusterEnrolledLinkError.invalidHandshake }
        let request = try decodeRequest(bytes)
        try selector.requireOperation(request.intent.operationUUID, in: header)
        let now = try ClusterEnrolledLinkHandshake.milliseconds()
        let handoff = try await session.verifiedHandoff(nowMilliseconds: now)
        guard handoff.clusterID == ClusterID(uuid: request.clusterUUID) else { throw ClusterEnrolledLinkError.unauthorizedPeer }
        let requireLive = try await session.handoffValidator(for: link, nowMilliseconds: now)
        try requireLive()
        let audit = recorder.map { ClusterExecutionWireAudit(recorder: $0, subject: handoff.nodeID.rawValue, side: .worker) }
        let reply = try await ClusterExecutionWireAudit.run(audit, request: auditRequest(request, bytes: bytes), beginning: "accepted") {
            try requireLive()
            let receipt = try await handler(request, handoff, requireLive)
            try requireLive()
            let reply = Reply(requestUUID: request.requestUUID, operationUUID: request.intent.operationUUID,
                nodePlanSHA256: request.intent.nodePlanSHA256, receipt: receipt)
            try reply.validate(for: request)
            return reply
        } outcome: { outcome($0.receipt) }
        let encoded = try ControlPlaneCanonicalJSON.encode(reply)
        try requireLive()
        try await stream.sendFrame(encoded, maximumPayloadBytes: replyLimit)
        try await stream.finishSending()
    }

    static func decodeRequest(_ bytes: Data) throws -> ClusterWorkerRunRequest {
        let request = try ClusterCanonicalWireJSON.decode(ClusterWorkerRunRequest.self, from: bytes, limit: requestLimit)
        try request.validate()
        return request
    }

    static func decodeReply(_ bytes: Data) throws -> Reply {
        try ClusterCanonicalWireJSON.decode(Reply.self, from: bytes, limit: replyLimit)
    }

    private static func auditRequest(_ request: ClusterWorkerRunRequest, bytes: Data) -> ClusterExecutionWireAudit.Request {
        .init(scope: .assignment, operation: request.intent.operationUUID, request: request.requestUUID, worker: request.intent.nodeUUID,
              planSHA256: request.intent.nodePlanSHA256, command: "run", payload: bytes)
    }

    private static func outcome(_ receipt: ClusterWorkerRunJournal.Receipt?) -> String {
        guard let receipt else { return "pending" }
        return receipt.succeeded ? "executed" : "failed"
    }
}

extension ClusterEnrolledHeartbeat.ControlSession {
    package func executeRun(
        _ request: ClusterWorkerRunRequest, timeout: Duration,
        recorder: (any ControlSecurityAuditRecording)? = nil, subject: String? = nil,
        authorize: @escaping @Sendable () throws -> Void
    ) async throws -> ClusterWorkerRunJournal.Receipt? {
        guard worker.identity.nodeID == ClusterNodeID(uuid: request.intent.nodeUUID),
              worker.identity.clusterID == ClusterID(uuid: request.clusterUUID) else { throw ClusterEnrolledLinkError.unauthorizedPeer }
        return try await withQUICTimeout(timeout) {
            let requireCurrent: @Sendable () throws -> Void = {
                try requireUnfenced()
                try authorize()
            }
            let audit = recorder.flatMap { recorder in
                subject.map { ClusterExecutionWireAudit(recorder: recorder, subject: $0, side: .control) }
            }
            return try await ClusterWorkerRunWire.send(request, audit: audit, authorize: requireCurrent) {
                try await openOperationStream(.runExecution, operation: request.intent.operationUUID,
                                              priority: .control, authorize: requireCurrent)
            }
        }
    }
}
