import CryptoKit
import Foundation
import HostwrightControlPlane

package struct ClusterExecutionWireAudit: Sendable {
    package enum Side: String { case control, worker }

    let recorder: any ControlSecurityAuditRecording
    let subject: String
    let side: Side

    package init(recorder: any ControlSecurityAuditRecording, subject: String, side: Side) {
        self.recorder = recorder
        self.subject = subject
        self.side = side
    }

    package struct Request: Sendable {
        package enum Scope: String { case assignment, link, planning, readiness, relay, rollout, rotation, secret, status }

        let scope: Scope
        let operation: UUID
        let request: UUID
        let worker: UUID
        let planSHA256: String?
        let command: String
        let payload: Data

        package init(scope: Scope, operation: UUID, request: UUID, worker: UUID, planSHA256: String?, command: String, payload: Data) {
            self.scope = scope
            self.operation = operation
            self.request = request
            self.worker = worker
            self.planSHA256 = planSHA256
            self.command = command
            self.payload = payload
        }
    }

    package func record(_ request: Request, outcome: String) throws {
        let operation = request.operation.uuidString.lowercased()
        let attempt = request.request.uuidString.lowercased()
        let node = request.worker.uuidString.lowercased()
        let digest = SHA256.hash(data: request.payload).map { String(format: "%02x", $0) }.joined()
        try recorder.record(.init(subjectID: subject, requestID: attempt, target: "cluster.node.\(node)", action: .operation,
            outcome: outcome, reasonCode: "cluster.\(request.scope.rawValue).\(request.command).\(outcome)",
            planRef: request.planSHA256.map { "sha256:\($0)" },
            operationRef: operation, payloadDigest: "sha256:\(digest)",
            deduplicationKey: "cluster:\(request.scope.rawValue):\(side.rawValue):\(operation):\(node):\(attempt):\(outcome)"))
    }

    package static func recordTerminal(_ write: @escaping @Sendable () throws -> Void) async throws {
        // An unstructured task inherits the state fence but can finish the audit write after caller cancellation.
        try await Task { try write() }.value
    }

    package static func run<Result>(
        _ audit: ClusterExecutionWireAudit?, request: Request, beginning: String, perform: () async throws -> Result, outcome: (Result) -> String
    ) async throws -> Result {
        guard let audit else { return try await perform() }
        try Task.checkCancellation()
        try audit.record(request, outcome: beginning)
        let result: Result
        do {
            result = try await perform()
        } catch {
            try await recordTerminal { try audit.record(request, outcome: "unconfirmed") }
            try Task.checkCancellation()
            throw error
        }
        let terminalOutcome = outcome(result)
        try await recordTerminal { try audit.record(request, outcome: terminalOutcome) }
        try Task.checkCancellation()
        return result
    }
}
