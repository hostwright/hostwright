import Foundation
import HostwrightControlPlane
import HostwrightSecrets
import HostwrightState

extension ClusterEnrolledHeartbeat {
    package typealias SecretStageHandler = @Sendable (
        ClusterWorkerPlanSliceRequest, String, ClusterSessionHandoff, @escaping @Sendable () throws -> Void
    ) async throws -> ClusterWorkerSecretStageReceipt

    package typealias SecretInstallAuthorizer = @Sendable (
        ClusterWorkerSecretInstallRequest, ClusterSessionHandoff, @escaping @Sendable () throws -> Void
    ) async throws -> (@Sendable (HostwrightSecretValue) async throws -> Void)
}

extension ClusterEnrolledHeartbeat.ControlSession {
    package func stageSecrets(
        _ request: ClusterWorkerPlanSliceRequest, confirmation: String, timeout: Duration,
        recorder: (any ControlSecurityAuditRecording)? = nil, subject: String? = nil,
        authorize: @escaping @Sendable () throws -> Void
    ) async throws -> ClusterWorkerSecretStageReceipt {
        guard worker.identity.nodeID == ClusterNodeID(uuid: request.targetNodeUUID) else {
            throw ClusterEnrolledLinkError.unauthorizedPeer
        }
        return try await withQUICTimeout(timeout) {
            try requireSecretWorker()
            try authorize()
            let stream = try await openStream()
            defer { stream.cancel() }
            let audit = recorder.flatMap { recorder in
                subject.map { ClusterExecutionWireAudit(recorder: recorder, subject: $0, side: .control) }
            }
            return try await ClusterWorkerSecretStageWire.send(request.executionAttempt(), confirmation: confirmation, on: stream, audit: audit) {
                try requireSecretWorker()
                try authorize()
            }
        }
    }

    package func installSecret(
        _ value: HostwrightSecretValue, request: ClusterWorkerSecretInstallRequest, timeout: Duration,
        recorder: (any ControlSecurityAuditRecording)? = nil, subject: String? = nil,
        authorize: @escaping @Sendable () throws -> Void
    ) async throws {
        guard worker.identity.nodeID == ClusterNodeID(uuid: request.scope.nodeUUID) else {
            throw ClusterEnrolledLinkError.unauthorizedPeer
        }
        try await withQUICTimeout(timeout) {
            try requireSecretWorker()
            try authorize()
            let stream = try await openStream()
            defer { stream.cancel() }
            let audit = recorder.flatMap { recorder in
                subject.map { ClusterExecutionWireAudit(recorder: recorder, subject: $0, side: .control) }
            }
            try await ClusterWorkerSecretValueWire.send(value, request: request, on: stream, audit: audit) {
                try requireSecretWorker()
                try authorize()
            }
        }
    }
}
