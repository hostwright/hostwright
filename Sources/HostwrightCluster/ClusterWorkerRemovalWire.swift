import CryptoKit
import Foundation
import HostwrightControlPlane
import HostwrightState
import Synchronization

package final class ClusterWorkerRemovalHandler: Sendable {
    private let reset: ClusterWorkerReset
    private let runtime: ClusterWorkerReset.RuntimeResolver
    private let acknowledgements = Mutex(0)

    package init(reset: ClusterWorkerReset, runtime: @escaping ClusterWorkerReset.RuntimeResolver) {
        self.reset = reset
        self.runtime = runtime
    }

    package var isAcknowledging: Bool { acknowledgements.withLock { $0 > 0 } }

    fileprivate func acknowledge(
        _ intent: ClusterWorkerRemovalIntent, control: ClusterCertificatePeer,
        audit: ClusterExecutionWireAudit?, request: ClusterExecutionWireAudit.Request,
        deliver: (ClusterWorkerResetRepository.Reset) async throws -> Void
    ) async throws {
        acknowledgements.withLock { $0 += 1 }
        defer { acknowledgements.withLock { $0 -= 1 } }
        let staged = try await ClusterExecutionWireAudit.run(audit, request: request, beginning: "accepted") {
            try reset.stageRemoval(intent, authenticatedControl: control, lockWaitMilliseconds: 1_500)
        } outcome: { _ in "staged" }
        try await deliver(staged)
    }

    fileprivate func exchangeRunProof(
        _ intent: ClusterWorkerRemovalIntent, references: [ClusterRunRemovalProof.Reference],
        control: ClusterCertificatePeer, stream: ClusterQUICStream, link: ClusterQUICLink, traced: Bool,
        audit: ClusterExecutionWireAudit?, request: ClusterExecutionWireAudit.Request
    ) async throws {
        acknowledgements.withLock { $0 += 1 }
        defer { acknowledgements.withLock { $0 -= 1 } }
        let (reply, proof, staged) = try await ClusterExecutionWireAudit.run(audit, request: request, beginning: "accepted") {
            let staged = try reset.stageRemoval(intent, authenticatedControl: control, lockWaitMilliseconds: 1_500, requireRunProofAck: true)
            let proof = try await reset.prepareRunRemovalProof(intent, reset: staged, references: references, runtime: runtime)
            try proof.requireRemoval(intent)
            let reply = try await ClusterWorkerRemovalWire.receiveRunProofAcknowledgement(proof, on: stream, traced: traced)
            return (reply, proof, staged)
        } outcome: { _ in "proof-acknowledged" }
        try reset.acknowledgeRunRemovalProof(proof, reset: staged)
        try await stream.sendFrame(reply, maximumPayloadBytes: reply.count)
        try await stream.finishSending()
        await link.waitForShutdown()
    }

    package func resumePending() async throws {
        _ = try await reset.resumePending(runtime: runtime)
    }
}

enum ClusterWorkerRemovalWire {
    static let request = ClusterOperationSelector.workerRemoval.legacy
    static let runProofTimeout = Duration.seconds(90)
    private static let runProofMaximumBytes = 524_288
    private static let maximumBytes = 4_096

    struct RunProofRequest: Codable {
        let intent: ClusterWorkerRemovalIntent
        let references: [ClusterRunRemovalProof.Reference]
    }

    struct Acknowledgement: Codable, Equatable, Sendable {
        let removalUUID: UUID
        let proofSHA256: String
    }

    private static func auditRequest(
        _ intent: ClusterWorkerRemovalIntent, linkOperationUUID: UUID, payload: Data, command: String = "worker-removal"
    ) -> ClusterExecutionWireAudit.Request {
        .init(scope: .link, operation: intent.id, request: linkOperationUUID, worker: intent.workerUUID,
              planSHA256: nil, command: command, payload: payload)
    }

    static func deliver(
        _ intent: ClusterWorkerRemovalIntent, linkOperationUUID: UUID,
        recorder: (any ControlSecurityAuditRecording)?, open: () async throws -> ClusterOperationSelector.Opened
    ) async throws {
        let payload = try ControlPlaneCanonicalJSON.encode(intent)
        let expected = acknowledgement(intent, payload: payload)
        let audit = recorder.map {
            ClusterExecutionWireAudit(recorder: $0, subject: intent.controlNodeUUID.uuidString.lowercased(), side: .control)
        }
        try await ClusterExecutionWireAudit.run(audit, request: auditRequest(intent, linkOperationUUID: linkOperationUUID, payload: payload),
            beginning: "issued") {
            let opened = try await open()
            let stream = opened.stream
            defer { stream.cancel() }
            try opened.authorize()
            try await stream.sendFrame(payload, maximumPayloadBytes: maximumBytes)
            try await stream.finishSending()
            guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: maximumBytes),
                  try await stream.receiveFrame(maximumPayloadBytes: 1) == nil,
                  try decode(Acknowledgement.self, bytes) == expected else {
                throw ClusterEnrolledLinkError.invalidHandshake
            }
            try opened.authorize()
        } outcome: { _ in "acknowledged" }
    }

    static func deliverRunProof(
        _ intent: ClusterWorkerRemovalIntent, references: [ClusterRunRemovalProof.Reference], linkOperationUUID: UUID,
        recorder: (any ControlSecurityAuditRecording)?, open: () async throws -> ClusterOperationSelector.Opened,
        commit: (ClusterRunRemovalProof) throws -> Void
    ) async throws {
        try ClusterRunRemovalProof.requireSortedReferences(references)
        let payload = try ControlPlaneCanonicalJSON.encode(RunProofRequest(intent: intent, references: references))
        let audit = recorder.map {
            ClusterExecutionWireAudit(recorder: $0, subject: intent.controlNodeUUID.uuidString.lowercased(), side: .control)
        }
        let attempt = auditRequest(intent, linkOperationUUID: linkOperationUUID, payload: payload, command: "worker-removal-run-proof")
        try await ClusterExecutionWireAudit.run(audit, request: attempt, beginning: "issued") {
            let opened = try await open()
            let stream = opened.stream
            defer { stream.cancel() }
            try opened.authorize()
            try await stream.sendFrame(payload, maximumPayloadBytes: runProofMaximumBytes)
            guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: runProofMaximumBytes) else {
                throw ClusterEnrolledLinkError.invalidHandshake
            }
            let proof = try decodeRunProof(bytes)
            try proof.requireRemoval(intent)
            try proof.requireRequestedRuns(references)
            try opened.authorize()
            try commit(proof)
            let acknowledgement = runProofAcknowledgement(bytes, removal: intent.id, traced: opened.traced)
            try await stream.sendFrame(acknowledgement, maximumPayloadBytes: acknowledgement.count)
            try await stream.finishSending()
            guard try await stream.receiveFrame(maximumPayloadBytes: acknowledgement.count) == acknowledgement,
                  try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else {
                throw ClusterEnrolledLinkError.invalidHandshake
            }
        } outcome: { _ in "acknowledged" }
    }

    static func receiveRunProofAcknowledgement(
        _ proof: ClusterRunRemovalProof, on stream: ClusterQUICStream, traced: Bool
    ) async throws -> Data {
        let bytes = try ControlPlaneCanonicalJSON.encode(proof)
        let reply = runProofAcknowledgement(bytes, removal: proof.removalUUID, traced: traced)
        try await stream.sendFrame(bytes, maximumPayloadBytes: runProofMaximumBytes)
        guard try await stream.receiveFrame(maximumPayloadBytes: reply.count) == reply,
              try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        return reply
    }

    static func runProofAcknowledgement(_ bytes: Data, removal: UUID, traced: Bool) -> Data {
        let digest = Data(SHA256.hash(data: bytes))
        return traced ? withUnsafeBytes(of: removal.uuid) { Data($0) } + digest : digest
    }

    static func receive(
        on stream: ClusterQUICStream, header: Data, link: ClusterQUICLink, session: ClusterLinkWorkerSession,
        recorder: (any ControlSecurityAuditRecording)?, handler: ClusterWorkerRemovalHandler, transferRunProof: Bool = false
    ) async throws {
        let selector: ClusterOperationSelector = transferRunProof ? .runRemovalProof : .workerRemoval
        _ = try await session.verifiedHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        try await selector.acknowledge(header, on: stream)
        guard let payload = try await stream.receiveFrame(maximumPayloadBytes: transferRunProof ? runProofMaximumBytes : maximumBytes) else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        let request = transferRunProof ? try decodeRunProofRequest(payload) : nil
        if request == nil {
            guard try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else { throw ClusterEnrolledLinkError.invalidHandshake }
        }
        let intent = try request?.intent ?? decodeIntent(payload)
        try selector.requireOperation(intent.id, in: header)
        let verified = try await session.verifiedControlPeerAndHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
        guard let previousEpoch = UInt64(exactly: intent.previousEpoch),
              verified.handoff.membershipEpoch.value <= previousEpoch,
              let linkOperationUUID = await session.authenticatedOperationUUID else {
            throw ClusterEnrolledLinkError.unauthorizedPeer
        }
        let audit = recorder.map { ClusterExecutionWireAudit(recorder: $0, subject: verified.handoff.nodeID.rawValue, side: .worker) }
        if let request {
            let attempt = auditRequest(intent, linkOperationUUID: linkOperationUUID, payload: payload, command: "worker-removal-run-proof")
            try await handler.exchangeRunProof(intent, references: request.references, control: verified.peer,
                                               stream: stream, link: link, traced: header != selector.legacy,
                                               audit: audit, request: attempt)
            return
        }
        let reply = acknowledgement(intent, payload: payload)
        let attempt = auditRequest(intent, linkOperationUUID: linkOperationUUID, payload: payload)
        try await handler.acknowledge(intent, control: verified.peer, audit: audit, request: attempt) { staged in
            defer { link.cancel() }
            guard staged.id == reply.removalUUID, staged.removalProofSHA256 == reply.proofSHA256 else {
                throw ClusterEnrolledLinkError.unauthorizedPeer
            }
            try await stream.sendFrame(ControlPlaneCanonicalJSON.encode(reply), maximumPayloadBytes: maximumBytes)
            try await stream.finishSending()
            await link.waitForShutdown()
        }
    }

    private static func acknowledgement(_ intent: ClusterWorkerRemovalIntent, payload: Data) -> Acknowledgement {
        let digest = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        return Acknowledgement(removalUUID: intent.id, proofSHA256: digest)
    }

    static func decodeRunProofRequest(_ bytes: Data) throws -> RunProofRequest {
        let request = try ClusterCanonicalWireJSON.decode(RunProofRequest.self, from: bytes, limit: runProofMaximumBytes)
        try request.intent.validate()
        try ClusterRunRemovalProof.requireSortedReferences(request.references)
        return request
    }

    static func decodeRunProof(_ bytes: Data) throws -> ClusterRunRemovalProof {
        try ClusterCanonicalWireJSON.decode(ClusterRunRemovalProof.self, from: bytes, limit: runProofMaximumBytes)
    }

    static func decodeIntent(_ bytes: Data) throws -> ClusterWorkerRemovalIntent {
        let intent = try decode(ClusterWorkerRemovalIntent.self, bytes)
        try intent.validate()
        return intent
    }

    static func decode<T: Codable>(_ type: T.Type, _ bytes: Data) throws -> T {
        guard (1...maximumBytes).contains(bytes.count) else { throw ClusterEnrolledLinkError.invalidHandshake }
        let value = try JSONDecoder().decode(type, from: bytes)
        guard try ControlPlaneCanonicalJSON.encode(value) == bytes else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        return value
    }
}
