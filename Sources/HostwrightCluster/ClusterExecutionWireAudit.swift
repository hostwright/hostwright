import CryptoKit
import Foundation
import HostwrightControlPlane

struct ClusterExecutionWireAudit: Sendable {
    enum Side: String { case control, worker }

    let recorder: any ControlSecurityAuditRecording
    let subject: String
    let side: Side

    struct Request {
        enum Scope: String { case assignment, planning, readiness, rollout, status }

        let scope: Scope
        let operation: UUID
        let request: UUID
        let worker: UUID
        let planSHA256: String?
        let command: String
        let payload: Data
    }

    func record(_ request: Request, outcome: String) throws {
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

    static func run<Result>(
        _ audit: ClusterExecutionWireAudit?, request: Request, beginning: String, perform: () async throws -> Result, outcome: (Result) -> String
    ) async throws -> Result {
        guard let audit else { return try await perform() }
        try audit.record(request, outcome: beginning)
        let result: Result
        do {
            result = try await perform()
        } catch {
            try audit.record(request, outcome: "unconfirmed")
            throw error
        }
        try audit.record(request, outcome: outcome(result))
        return result
    }
}
