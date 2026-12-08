import Foundation
import HostwrightControlPlane
import HostwrightCore
import HostwrightSecrets
import HostwrightState

package struct ClusterWorkerSecretInstallRequest: Codable, Equatable, Sendable {
    package let requestUUID: UUID
    package let operationUUID: UUID
    package let binding: ClusterAssignmentBinding
    package let scope: ClusterSecretBindingScope
    package let controlRelease: String

    package init(operationUUID: UUID, binding: ClusterAssignmentBinding, scope: ClusterSecretBindingScope) {
        requestUUID = UUID()
        self.operationUUID = operationUUID
        self.binding = binding
        self.scope = scope
        controlRelease = HostwrightIdentity.version
    }

    func validate() throws {
        guard scope.assignmentUUID == binding.assignmentUUID, scope.projectUUID == binding.projectUUID else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        try ClusterNodeSessionMode(localRelease: HostwrightIdentity.version, peerRelease: controlRelease).require(.secret)
    }
}

enum ClusterWorkerSecretValueWire {
    static let selector = ClusterOperationSelector.secretInstall
    private static let version: UInt8 = 1
    private static let maximumHeaderBytes = 4 * 1024
    private static let valueHeaderBytes = 1 + MemoryLayout<uuid_t>.size
    private static let maximumValueFrameBytes = HostwrightSecretValue.maximumByteCount + valueHeaderBytes

    struct Receipt: Codable, Equatable {
        enum Phase: String, Codable { case ready, installed }

        let requestUUID: UUID
        let operationUUID: UUID
        let bindingUUID: UUID
        let phase: Phase

        init(_ request: ClusterWorkerSecretInstallRequest, phase: Phase) {
            requestUUID = request.requestUUID
            operationUUID = request.operationUUID
            bindingUUID = request.scope.bindingUUID
            self.phase = phase
        }
    }

    static func send(
        _ value: HostwrightSecretValue, request: ClusterWorkerSecretInstallRequest, audit: ClusterExecutionWireAudit?,
        authorize: @Sendable () throws -> Void, open: () async throws -> ClusterOperationSelector.Opened
    ) async throws {
        try request.validate()
        let header = try ControlPlaneCanonicalJSON.encode(request)
        try authorize()
        try await ClusterExecutionWireAudit.run(audit, request: auditRequest(request, header: header), beginning: "issued") {
            let opened = try await open()
            let stream = opened.stream
            defer { stream.cancel() }
            try opened.authorize()
            try await stream.sendFrame(header, maximumPayloadBytes: maximumHeaderBytes)
            guard let ready = try await stream.receiveFrame(maximumPayloadBytes: maximumHeaderBytes),
                  try decodeReceipt(ready) == Receipt(request, phase: .ready) else {
                throw ClusterEnrolledLinkError.invalidHandshake
            }
            try opened.authorize()
            try await stream.sendFrame(encodeValue(value, operation: request.operationUUID), maximumPayloadBytes: maximumValueFrameBytes)
            try await stream.finishSending()
            guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: maximumHeaderBytes),
                  try await stream.receiveFrame(maximumPayloadBytes: 1) == nil,
                  try decodeReceipt(bytes) == Receipt(request, phase: .installed) else {
                throw ClusterEnrolledLinkError.invalidHandshake
            }
            try opened.authorize()
        } outcome: { _ in "installed" }
        try authorize()
    }

    static func decodeRequest(_ bytes: Data) throws -> ClusterWorkerSecretInstallRequest {
        let request = try ClusterCanonicalWireJSON.decode(ClusterWorkerSecretInstallRequest.self, from: bytes, limit: maximumHeaderBytes)
        try request.validate()
        return request
    }

    static func decodeReceipt(_ bytes: Data) throws -> Receipt {
        try ClusterCanonicalWireJSON.decode(Receipt.self, from: bytes, limit: maximumHeaderBytes)
    }

    static func decodeRequest(_ bytes: Data, selectorHeader: Data) throws -> ClusterWorkerSecretInstallRequest {
        let request = try decodeRequest(bytes)
        try selector.requireOperation(request.operationUUID, in: selectorHeader)
        return request
    }

    static func serve(
        on stream: ClusterQUICStream, selectorHeader: Data, link: ClusterQUICLink, session: ClusterLinkWorkerSession,
        recorder: (any ControlSecurityAuditRecording)?, authorize: ClusterEnrolledHeartbeat.SecretInstallAuthorizer
    ) async throws {
        let now = try ClusterEnrolledLinkHandshake.milliseconds()
        let handoff = try await session.verifiedHandoff(nowMilliseconds: now)
        let requireLive = try await session.handoffValidator(for: link, nowMilliseconds: now)
        try requireLive()
        try await selector.acknowledge(selectorHeader, on: stream)
        guard let header = try await stream.receiveFrame(maximumPayloadBytes: maximumHeaderBytes) else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        let request = try decodeRequest(header, selectorHeader: selectorHeader)
        try requireLive()
        let install = try await authorize(request, handoff, requireLive)
        let audit = recorder.map { ClusterExecutionWireAudit(recorder: $0, subject: handoff.nodeID.rawValue, side: .worker) }
        try await ClusterExecutionWireAudit.run(audit, request: auditRequest(request, header: header), beginning: "accepted") {
            try requireLive()
            try await stream.sendFrame(ControlPlaneCanonicalJSON.encode(Receipt(request, phase: .ready)), maximumPayloadBytes: maximumHeaderBytes)
            guard let bytes = try await stream.receiveFrame(maximumPayloadBytes: maximumValueFrameBytes),
                  try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else {
                throw ClusterEnrolledLinkError.invalidHandshake
            }
            let value = try decodeValue(bytes, operation: request.operationUUID)
            try requireLive()
            try await install(value)
            try requireLive()
        } outcome: { _ in "installed" }
        try requireLive()
        try await stream.sendFrame(ControlPlaneCanonicalJSON.encode(Receipt(request, phase: .installed)), maximumPayloadBytes: maximumHeaderBytes)
        try await stream.finishSending()
    }

    static func encodeValue(_ value: HostwrightSecretValue, operation: UUID) -> Data {
        valueHeader(operation) + value.utf8Data
    }

    static func decodeValue(_ bytes: Data, operation: UUID) throws -> HostwrightSecretValue {
        guard bytes.count <= maximumValueFrameBytes, bytes.starts(with: valueHeader(operation)) else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
        return try HostwrightSecretValue(utf8Data: bytes.dropFirst(valueHeaderBytes))
    }

    static func evaluateValueFrame(_ bytes: Data) {
        guard (valueHeaderBytes...maximumValueFrameBytes).contains(bytes.count), bytes.first == version else { return }
        let operation = bytes.dropFirst().prefix(valueHeaderBytes - 1).withUnsafeBytes {
            UUID(uuid: $0.loadUnaligned(as: uuid_t.self))
        }
        _ = try? decodeValue(bytes, operation: operation)
    }

    private static func valueHeader(_ operation: UUID) -> Data {
        withUnsafeBytes(of: operation.uuid) { Data([version]) + Data($0) }
    }

    private static func auditRequest(_ request: ClusterWorkerSecretInstallRequest, header: Data) -> ClusterExecutionWireAudit.Request {
        .init(scope: .secret, operation: request.operationUUID, request: request.requestUUID, worker: request.scope.nodeUUID,
              planSHA256: request.binding.nodePlanSHA256, command: "delivery", payload: header)
    }

}
