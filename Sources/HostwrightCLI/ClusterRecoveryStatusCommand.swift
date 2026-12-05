import HostwrightCore
import HostwrightState

extension CLICommand {
    static func clusterCommand(arguments: [String]) throws -> CLICommand {
        switch arguments.dropFirst().first {
        case "init": return try clusterInitCommand(arguments: arguments)
        case "events": return try eventsCommand(arguments: Array(arguments.dropFirst()), clusterOnly: true)
        case "recover": return try clusterRecoveryStatusCommand(arguments: arguments)
        default: throw CLIUsageError("Use cluster init, cluster events, or cluster recover.")
        }
    }

    private static func clusterInitCommand(arguments: [String]) throws -> CLICommand {
        if arguments.count == 2 { return .clusterInit(output: .text) }
        if Array(arguments.dropFirst(2)) == ["--json"] { return .clusterInit(output: .json) }
        guard arguments.count == 4, arguments[2] == "--output" else {
            throw CLIUsageError("cluster init accepts only --json or --output text|json.")
        }
        return .clusterInit(output: try parseOutputValue(arguments: arguments, index: 2, commandName: "cluster init"))
    }

    private static func clusterRecoveryStatusCommand(arguments: [String]) throws -> CLICommand {
        switch Array(arguments.dropFirst(2)) {
        case ["status"]: return .clusterRecoveryStatus(output: .text)
        case ["status", "--json"]: return .clusterRecoveryStatus(output: .json)
        case let options where options.count == 3 && options[0] == "status" && options[1] == "--output":
            return .clusterRecoveryStatus(output: try parseOutputValue(arguments: arguments, index: 3, commandName: "cluster recover status"))
        case let options where options.first == "release" || options.first == "reauthorize":
            return .clusterRecoveryChange(try ClusterRecoveryChange.parse(options))
        default:
            throw CLIUsageError("Use cluster recover status, release, or reauthorize.")
        }
    }
}

enum ClusterRecoveryStatusCommand {
    static func run(output: CLIOutputFormat, environment: CLIEnvironment) throws -> CLIRunResult {
        guard let repository = environment.clusterRecoveryStatus,
              environment.lifecycleScheduler != nil else {
            throw HostwrightDiagnostic(code: .daemonDenied, message: "Cluster recovery status requires the authenticated control daemon.")
        }
        let recovery: ClusterRestoreRecoveryStatus?
        do {
            recovery = try repository.status()
        } catch {
            throw HostwrightDiagnostic(code: .stateStoreUnavailable, message: "The daemon could not read cluster recovery status.")
        }
        guard let status = recovery else {
            throw HostwrightDiagnostic(code: .daemonUnavailable, message: "There is no cluster restore recovery in this store.")
        }
        if output == .json { return CLIRunResult(standardOutput: CLIJSON.codable(status)) }
        var lines = ["Recovery \(status.recoveryUUID)", "Hold \(status.held ? "active" : "released")"]
        lines += status.inventoriedNodes.map { "Inventoried worker \($0)" }
        lines += status.partialInventoryNodes.map { "Inventory incomplete for worker \($0)" }
        lines += status.unresolvedNodes.map { "Worker without inventory \($0)" }
        lines += status.reauthorizationPendingNodes.map { "Reauthorization pending for worker \($0)" }
        return CLIRunResult(standardOutput: lines.joined(separator: "\n") + "\n")
    }
}
