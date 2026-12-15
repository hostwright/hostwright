import Foundation
import HostwrightControlPlane
import HostwrightCore
import HostwrightObservability
import HostwrightRuntime
import HostwrightState

package struct ClusterWorkerPlanSliceRequest: Codable, Equatable, Sendable {
    package enum Command: String, Codable, Sendable { case up, down, start, remove, stop, update }

    package struct Down: Codable, Equatable, Sendable {
        package let predecessor: ClusterAssignmentBinding
        package let previousOperationUUID: UUID
        package let scheduleSHA256: String
        package let wave: Int?

        package init(predecessor: ClusterAssignmentBinding, previousOperationUUID: UUID, scheduleSHA256: String, wave: Int? = nil) {
            self.predecessor = predecessor
            self.previousOperationUUID = previousOperationUUID
            self.scheduleSHA256 = scheduleSHA256
            self.wave = wave
        }
    }

    package struct SupersededStop: Codable, Equatable, Sendable {
        package let predecessor: ClusterAssignmentBinding
        package let previousOperationUUID: UUID
        package let retainsLocalPlacements: Bool?
        package let retiresLocalPlacements: Bool?

        package init(predecessor: ClusterAssignmentBinding, previousOperationUUID: UUID, retainsLocalPlacements: Bool = false,
                     retiresLocalPlacements: Bool = false) {
            self.predecessor = predecessor
            self.previousOperationUUID = previousOperationUUID
            self.retainsLocalPlacements = retainsLocalPlacements ? true : nil
            self.retiresLocalPlacements = retiresLocalPlacements ? true : nil
        }
    }

    package struct Start: Codable, Equatable, Sendable {
        package let predecessor: ClusterAssignmentBinding
        package let previousOperationUUID: UUID
        package let previousKind: ClusterInitialUpJournal.TeardownKind

        package init(predecessor: ClusterAssignmentBinding, previousOperationUUID: UUID, previousKind: ClusterInitialUpJournal.TeardownKind) {
            self.predecessor = predecessor
            self.previousOperationUUID = previousOperationUUID
            self.previousKind = previousKind
        }
    }

    package struct Removal: Codable, Equatable, Sendable {
        package let predecessor: ClusterAssignmentBinding
        package let previousOperationUUID: UUID
        package let cleanup: Bool?

        package init(predecessor: ClusterAssignmentBinding, previousOperationUUID: UUID, cleanup: Bool = false) {
            self.predecessor = predecessor
            self.previousOperationUUID = previousOperationUUID
            self.cleanup = cleanup ? true : nil
        }
    }

    private struct Generation: Codable, Equatable, Sendable {
        let nodeUUID: UUID
        let generation: Int64
    }

    package private(set) var requestUUID: UUID
    package let targetNodeUUID: UUID
    package let operationUUID: UUID
    package let binding: ClusterAssignmentBinding?
    package let offer: ClusterAssignmentOffer?
    package let command: Command
    package let timeoutSeconds: Int
    package let parallelism: Int
    package let controlRelease: String
    package let down: Down?
    package let imageTrust: ClusterDelegatedImageTrustBundle?
    package let supersededStop: SupersededStop?
    package let removal: Removal?
    package let start: Start?
    package let endpointSlice: ClusterServiceEndpointSlice?
    package let runtimeProvider: RuntimeProviderSelection?
    private let generations: [Generation]

    package init(
        requestUUID: UUID = UUID(), targetNodeUUID: UUID, operationUUID: UUID,
        binding: ClusterAssignmentBinding? = nil, offer: ClusterAssignmentOffer? = nil, command: Command, timeoutSeconds: Int,
        parallelism: Int, assignmentGenerations: [UUID: Int64], controlRelease: String = HostwrightIdentity.version, down: Down? = nil,
        imageTrust: ClusterDelegatedImageTrustBundle? = nil,
        supersededStop: SupersededStop? = nil, removal: Removal? = nil, start: Start? = nil,
        endpointSlice: ClusterServiceEndpointSlice? = nil, runtimeProvider: RuntimeProviderSelection? = nil
    ) throws {
        self.requestUUID = requestUUID
        self.targetNodeUUID = targetNodeUUID
        self.operationUUID = operationUUID
        self.binding = binding
        self.offer = offer
        self.command = command
        self.timeoutSeconds = timeoutSeconds
        self.parallelism = parallelism
        self.controlRelease = controlRelease
        self.down = down
        self.imageTrust = imageTrust
        self.supersededStop = supersededStop
        self.removal = removal
        self.start = start
        self.endpointSlice = endpointSlice
        self.runtimeProvider = runtimeProvider
        generations = assignmentGenerations.map { Generation(nodeUUID: $0.key, generation: $0.value) }
            .sorted { $0.nodeUUID.uuidString < $1.nodeUUID.uuidString }
        try validate()
    }

    func executionAttempt() -> Self {
        var attempt = self
        attempt.requestUUID = UUID()
        return attempt
    }

    package var assignmentGenerations: [UUID: Int64] {
        Dictionary(generations.map { ($0.nodeUUID, $0.generation) }, uniquingKeysWith: { first, _ in first })
    }

    func validate() throws {
        guard (binding != nil) != (offer != nil), (1...300).contains(timeoutSeconds), (1...32).contains(parallelism),
              (1...512).contains(generations.count), generations == generations.sorted(by: { $0.nodeUUID.uuidString < $1.nodeUUID.uuidString }),
              Set(generations.map(\.nodeUUID)).count == generations.count, generations.allSatisfy({ $0.generation > 0 }),
              assignmentGenerations[targetNodeUUID] == (binding?.generation ?? offer?.generation) else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        let validTeardown = switch command {
        case .down: down != nil && supersededStop == nil
        case .stop: (down != nil) != (supersededStop != nil)
        default: down == nil && supersededStop == nil
        }
        guard validTeardown, (command == .remove) == (removal != nil), (command == .start) == (start != nil) else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        if let runtimeProvider {
            guard command == .up, offer != nil, runtimeProvider.explicitProviderID != nil else {
                throw ClusterEnrolledLinkError.invalidHandshake
            }
        }
        if let stop = supersededStop {
            let previous = stop.predecessor
            guard stop.retainsLocalPlacements != false, stop.retiresLocalPlacements != false,
                  stop.retainsLocalPlacements == nil || stop.retiresLocalPlacements == nil,
                  let offer, offer.projectUUID == previous.projectUUID, offer.generation > previous.generation,
                  offer.assignmentUUID != previous.assignmentUUID, offer.fencingToken != previous.fencingToken,
                  operationUUID != stop.previousOperationUUID, parallelism == 1, generations.count == 1,
                  (offer.inputs.manifestSHA256 != previous.manifestSHA256) == (stop.retiresLocalPlacements == true),
                  offer.inputs.placementMapSHA256 != previous.placementMapSHA256
            else { throw ClusterEnrolledLinkError.invalidHandshake }
        }
        if let imageTrust {
            guard command == .up || command == .start, offer != nil else { throw ClusterEnrolledLinkError.invalidHandshake }
            try imageTrust.validate()
        }
        if let endpointSlice {
            guard command == .up, let offer, endpointSlice.projectUUID == offer.projectUUID,
                  endpointSlice.nodeUUID == targetNodeUUID, !endpointSlice.services.isEmpty else {
                throw ClusterEnrolledLinkError.invalidHandshake
            }
        }
        if let down {
            let previous = down.predecessor
            guard let offer, offer.projectUUID == previous.projectUUID, previous.generation < Int64.max,
                  offer.generation == previous.generation + 1, offer.assignmentUUID != previous.assignmentUUID,
                  offer.fencingToken != previous.fencingToken, operationUUID != down.previousOperationUUID,
                  offer.inputs.manifestSHA256 == previous.manifestSHA256, offer.inputs.placementMapSHA256 == previous.placementMapSHA256,
                  down.scheduleSHA256.wholeMatch(of: /[0-9a-f]{64}/) != nil, down.wave.map({ $0 >= 0 }) ?? true else {
                throw ClusterEnrolledLinkError.invalidHandshake
            }
        }
        if let previous = start?.predecessor ?? removal?.predecessor,
           let previousOperation = start?.previousOperationUUID ?? removal?.previousOperationUUID {
            guard let offer, offer.projectUUID == previous.projectUUID, previous.generation < Int64.max,
                  offer.generation == previous.generation + 1, offer.assignmentUUID != previous.assignmentUUID,
                  offer.fencingToken != previous.fencingToken, operationUUID != previousOperation,
                  offer.inputs.manifestSHA256 == previous.manifestSHA256, offer.inputs.placementMapSHA256 == previous.placementMapSHA256 else {
                throw ClusterEnrolledLinkError.invalidHandshake
            }
        }
        _ = try ClusterNodeSessionMode(localRelease: HostwrightIdentity.version, peerRelease: controlRelease)
    }
}

package struct ClusterWorkerPlanRefusal: Error, Encodable, Equatable, Sendable {
    package let nodeUUID: UUID
    package let reason: ClusterAssignmentRefusalReason

    package init(nodeUUID: UUID, reason: ClusterAssignmentRefusalReason) {
        self.nodeUUID = nodeUUID
        self.reason = reason
    }
}

extension ClusterWorkerPlanSliceRequest {
    // Planning includes signed audit writes and local runtime inspection on both peers.
    package static let maximumPlanningTime = Duration.seconds(30)
    package var planningTimeout: Duration { min(.seconds(timeoutSeconds), Self.maximumPlanningTime) }
}

enum ClusterWorkerPlanSliceWire {
    private static let maximumRequestBytes = 65_536
    private static let maximumResponseBytes = 512

    struct Reply: Codable {
        let requestUUID: UUID
        let clusterOperationUUID: UUID
        let nodePlanSHA256: String?
        let refusal: ClusterAssignmentRefusalReason?

        func requireMatching(_ request: ClusterWorkerPlanSliceRequest) throws {
            guard requestUUID == request.requestUUID, clusterOperationUUID == request.operationUUID else {
                throw ClusterEnrolledLinkError.invalidHandshake
            }
        }
    }

    private static func auditRequest(_ request: ClusterWorkerPlanSliceRequest, bytes: Data) -> ClusterExecutionWireAudit.Request {
        .init(scope: .planning, operation: request.operationUUID, request: request.requestUUID, worker: request.targetNodeUUID,
              planSHA256: request.binding?.nodePlanSHA256, command: request.command.rawValue, payload: bytes)
    }

    static func send(
        _ request: ClusterWorkerPlanSliceRequest, audit: ClusterExecutionWireAudit?, authorize: @Sendable () throws -> Void,
        open: (ClusterOperationSelector) async throws -> ClusterOperationSelector.Opened
    ) async throws -> String {
        try request.validate()
        guard request.down?.wave == nil else { throw ClusterEnrolledLinkError.invalidHandshake }
        let offer = request.offer != nil
        let bytes = try ControlPlaneCanonicalJSON.encode(request)
        try authorize()
        let reply = try await ClusterExecutionWireAudit.run(audit, request: auditRequest(request, bytes: bytes), beginning: "issued") {
            let opened = try await open(offer ? .planOffer : .planSlice)
            let stream = opened.stream
            defer { stream.cancel() }
            try opened.authorize()
            try await stream.sendFrame(bytes, maximumPayloadBytes: offer ? ClusterLinkFrame.maximumPayloadBytes : maximumRequestBytes)
            try await stream.finishSending()
            guard let response = try await stream.receiveFrame(maximumPayloadBytes: maximumResponseBytes),
                  try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else {
                throw ClusterEnrolledLinkError.invalidHandshake
            }
            let reply = try decodeReply(response)
            try reply.requireMatching(request)
            switch (reply.nodePlanSHA256, reply.refusal) {
            case (let hash?, nil) where validDigest(hash): break
            case (nil, let refusal?) where allowsRefusal(refusal, for: request): break
            default: throw ClusterEnrolledLinkError.invalidHandshake
            }
            try opened.authorize()
            return reply
        } outcome: { $0.refusal == nil ? "planned" : "refused" }
        if let refusal = reply.refusal {
            throw ClusterWorkerPlanRefusal(nodeUUID: request.targetNodeUUID, reason: refusal)
        }
        guard let hash = reply.nodePlanSHA256 else { throw ClusterEnrolledLinkError.invalidHandshake }
        return hash
    }

    static func decodeReply(_ bytes: Data) throws -> Reply {
        try ClusterCanonicalWireJSON.decode(Reply.self, from: bytes, limit: maximumResponseBytes)
    }

    static func decodeRequest(_ bytes: Data, isOffer: Bool) throws -> ClusterWorkerPlanSliceRequest {
        let limit = isOffer ? ClusterLinkFrame.maximumPayloadBytes : maximumRequestBytes
        let request = try ClusterCanonicalWireJSON.decode(ClusterWorkerPlanSliceRequest.self, from: bytes, limit: limit)
        try request.validate()
        guard (request.offer != nil) == isOffer, request.down?.wave == nil else { throw ClusterEnrolledLinkError.invalidHandshake }
        return request
    }

    static func serve(
        on stream: ClusterQUICStream, header: Data, link: ClusterQUICLink, session: ClusterLinkWorkerSession,
        receiveTimeout: Duration,
        recorder: (any ControlSecurityAuditRecording)?,
        planner: @Sendable (ClusterWorkerPlanSliceRequest, ClusterSessionHandoff) async throws -> String
    ) async throws {
        _ = try await session.verifiedHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        let isOffer = ClusterOperationSelector.planOffer.matches(header)
        let selector: ClusterOperationSelector = isOffer ? .planOffer : .planSlice
        // A stalled sender still gets only the heartbeat exchange window to submit a complete frame.
        let bytes = try await withQUICTimeout(receiveTimeout) {
            try await selector.acknowledge(header, on: stream)
            guard let frame = try await stream.receiveFrame(
                maximumPayloadBytes: isOffer ? ClusterLinkFrame.maximumPayloadBytes : maximumRequestBytes
            ), try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else {
                throw ClusterEnrolledLinkError.invalidHandshake
            }
            return frame
        }
        let request = try decodeRequest(bytes, isOffer: isOffer)
        try selector.requireOperation(request.operationUUID, in: header)
        try ClusterNodeSessionMode(localRelease: HostwrightIdentity.version, peerRelease: request.controlRelease).require(.assignment)
        let now = try ClusterEnrolledLinkHandshake.milliseconds()
        let handoff = try await session.verifiedHandoff(nowMilliseconds: now)
        let requireLive = try await session.handoffValidator(for: link, nowMilliseconds: now)
        try requireLive()
        let audit = recorder.map { ClusterExecutionWireAudit(recorder: $0, subject: handoff.nodeID.rawValue, side: .worker) }
        let reply = try await ClusterExecutionWireAudit.run(audit, request: auditRequest(request, bytes: bytes), beginning: "accepted") {
            let reply: Reply
            do {
                let hash = try await planner(request, handoff)
                guard validDigest(hash) else { throw ClusterEnrolledLinkError.invalidHandshake }
                reply = .init(requestUUID: request.requestUUID, clusterOperationUUID: request.operationUUID, nodePlanSHA256: hash, refusal: nil)
            } catch let refusal as ClusterWorkerPlanRefusal
                where refusal.nodeUUID == request.targetNodeUUID && allowsRefusal(refusal.reason, for: request) {
                reply = .init(requestUUID: request.requestUUID, clusterOperationUUID: request.operationUUID, nodePlanSHA256: nil, refusal: refusal.reason)
            }
            try Task.checkCancellation()
            try requireLive()
            return reply
        } outcome: { $0.refusal == nil ? "planned" : "refused" }
        try await stream.sendFrame(
            ControlPlaneCanonicalJSON.encode(reply),
            maximumPayloadBytes: maximumResponseBytes
        )
        try await stream.finishSending()
    }

    private static func allowsRefusal(_ refusal: ClusterAssignmentRefusalReason, for request: ClusterWorkerPlanSliceRequest) -> Bool {
        guard request.offer != nil else { return false }
        return request.command == .up || (request.command == .down && refusal == .staleAssignment)
    }

    private static func validDigest(_ value: String) -> Bool {
        value.wholeMatch(of: /[0-9a-f]{64}/) != nil
    }
}

extension ClusterEnrolledHeartbeat.ControlSession {
    package func planSlice(
        _ request: ClusterWorkerPlanSliceRequest, timeout: Duration,
        recorder: (any ControlSecurityAuditRecording)? = nil, subject: String? = nil,
        authorize: @escaping @Sendable () throws -> Void = {}
    ) async throws -> String {
        guard worker.identity.nodeID == ClusterNodeID(uuid: request.targetNodeUUID) else {
            throw ClusterEnrolledLinkError.unauthorizedPeer
        }
        return try await withQUICTimeout(timeout) {
            let requireCurrent: @Sendable () throws -> Void = {
                try requireUnfenced()
                try authorize()
            }
            let audit = recorder.flatMap { recorder in
                subject.map { ClusterExecutionWireAudit(recorder: recorder, subject: $0, side: .control) }
            }
            return try await ClusterWorkerPlanSliceWire.send(request, audit: audit, authorize: requireCurrent) {
                try await openOperationStream($0, operation: request.operationUUID, priority: .control, authorize: requireCurrent)
            }
        }
    }
}
