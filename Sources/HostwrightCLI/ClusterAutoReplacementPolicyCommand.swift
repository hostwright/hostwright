import HostwrightCore

public struct ClusterAutoReplacementPolicyOptions: Equatable, Sendable {
    package static let operation = "cluster.policy.auto-replacement"
    package let requestedEnabled: Bool?
    private let output: CLIOutputFormat

    static func parse(_ arguments: [String]) throws -> Self {
        let invalid = CLIUsageError("Use hostwright cluster policy auto-replacement status|enable|disable [--json].")
        guard (4...5).contains(arguments.count), arguments.count == 4 || arguments[4] == "--json" else {
            throw invalid
        }
        let enabled: Bool?
        switch arguments[3] {
        case "status": enabled = nil
        case "enable": enabled = true
        case "disable": enabled = false
        default: throw invalid
        }
        return Self(requestedEnabled: enabled, output: arguments.count == 5 ? .json : .text)
    }

    func run(environment: CLIEnvironment) throws -> CLIRunResult {
        guard let applyPolicy = environment.clusterAutoReplacementPolicy, let caller = environment.clusterLifecycleCaller else {
            throw HostwrightDiagnostic(code: .daemonDenied, message: "Automatic replacement policy requires an initialized control daemon.")
        }
        try Task.checkCancellation()
        if HostwrightCancellationContext.token?.isCancelled == true { throw CancellationError() }
        let enabled = try applyPolicy(self, caller)
        if output == .json {
            return CLIRunResult(standardOutput: CLIJSON.render(["kind": Self.operation, "enabled": enabled]))
        }
        return CLIRunResult(standardOutput: "Automatic replacement is \(enabled ? "enabled" : "disabled").\n")
    }
}
