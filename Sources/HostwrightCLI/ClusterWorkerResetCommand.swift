import Foundation
import HostwrightCluster
import HostwrightCore
import HostwrightState

public struct ClusterWorkerResetOptions: Equatable, Sendable {
    public let confirmation: String?
    let output: CLIOutputFormat

    static func parse(_ arguments: [String]) throws -> Self {
        let confirmation: String?
        let firstOutput: Int
        switch arguments.dropFirst(2).first {
        case "--dry-run":
            confirmation = nil
            firstOutput = 3
        case "--confirm-plan":
            guard arguments.indices.contains(3), arguments[3].wholeMatch(of: /[0-9a-f]{64}/) != nil else {
                throw CLIUsageError("node reset requires the SHA-256 from its dry run.")
            }
            confirmation = arguments[3]
            firstOutput = 4
        default:
            throw CLIUsageError("Use node reset --dry-run or node reset --confirm-plan <sha256>.")
        }
        let output: CLIOutputFormat
        switch Array(arguments.dropFirst(firstOutput)) {
        case [], ["--output", "text"]: output = .text
        case ["--json"], ["--output", "json"]: output = .json
        default: throw CLIUsageError("Select one output format for node reset.")
        }
        return Self(confirmation: confirmation, output: output)
    }

    func run(environment: CLIEnvironment) throws -> CLIRunResult {
        guard let reset = environment.clusterWorkerReset else {
            throw HostwrightDiagnostic(code: .daemonDenied, message: "Run node reset on the worker's authenticated local daemon.")
        }
        do {
            if let confirmation {
                let result = try hostwrightWaitForAsync {
                    try await reset.confirmOffline(planSHA256: confirmation, runtime: environment.runtimeAdapterForProvider)
                }
                return render(node: result.nodeUUID.uuidString.lowercased(), digest: result.planSHA256, completed: true)
            }
            let plan = try reset.preview()
            return try render(node: plan.membership.nodeUUID.uuidString.lowercased(), digest: plan.sha256(),
                              completed: false, count: plan.targets.count)
        } catch ClusterWorkerResetError.workerRequired {
            throw HostwrightDiagnostic(code: .daemonDenied, message: "Worker reset requires local enrolled worker state.")
        } catch ClusterWorkerResetError.confirmationMismatch {
            throw HostwrightDiagnostic(code: .confirmationMismatch, message: "The worker reset plan changed. Run a new dry run.")
        } catch ClusterWorkerResetError.cleanupIncomplete {
            throw HostwrightDiagnostic(code: .daemonPartialEffect, message: "Worker cleanup is incomplete. Retry with the same confirmed plan after resolving the local runtime or Keychain error.")
        }
    }

    private func render(node: String, digest: String, completed: Bool, count: Int? = nil) -> CLIRunResult {
        let disposition = completed ? "completed" : "preview"
        if output == .json {
            var result: [String: Any] = [
                "kind": "node.reset", "nodeUUID": node, "planSHA256": digest, "disposition": disposition,
            ]
            if let count { result["targets"] = count }
            return CLIRunResult(standardOutput: CLIJSON.render(result))
        }
        if completed {
            return CLIRunResult(standardOutput: "Reset worker \(node).\n")
        }
        return CLIRunResult(standardOutput: "Worker \(node) has \(count ?? 0) owned cleanup targets.\nPlan SHA-256 \(digest)\n")
    }
}
