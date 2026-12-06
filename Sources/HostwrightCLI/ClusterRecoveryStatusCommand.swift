import HostwrightCore
import HostwrightRuntime
import HostwrightState

extension CLICommand {
    static func recoveryCommand(arguments: [String]) throws -> CLICommand {
        var stateDatabasePath: String?
        var projectName: String?
        var output: CLIOutputFormat = .text
        var groupID: String?
        var confirmationPlanSHA256: String?
        var timeoutSeconds = 120
        let operation: String?
        var index: Int

        if arguments.count > 1, ["resume", "rollback"].contains(arguments[1]) {
            operation = arguments[1]
            index = 2
        } else {
            operation = nil
            index = 1
        }

        while index < arguments.count {
            switch arguments[index] {
            case "--state-db":
                guard index + 1 < arguments.count else {
                    throw CLIUsageError("recovery requires a value after --state-db.")
                }
                stateDatabasePath = arguments[index + 1]
                index += 2
            case "--project":
                guard index + 1 < arguments.count else {
                    throw CLIUsageError("recovery requires a value after --project.")
                }
                projectName = arguments[index + 1]
                index += 2
            case "--json":
                output = .json
                index += 1
            case "--output":
                output = try parseOutputValue(arguments: arguments, index: index, commandName: "recovery")
                index += 2
            case "--group":
                guard operation != nil, groupID == nil, index + 1 < arguments.count else {
                    throw CLIUsageError(
                        "recovery resume/rollback requires exactly one value after --group."
                    )
                }
                let candidate = arguments[index + 1].lowercased()
                guard HostwrightResourceUUID.isValid(candidate) else {
                    throw CLIUsageError(
                        "recovery --group requires the exact lifecycle operation-group UUID."
                    )
                }
                groupID = candidate
                index += 2
            case "--confirm-plan":
                guard operation != nil,
                      confirmationPlanSHA256 == nil,
                      index + 1 < arguments.count else {
                    throw CLIUsageError(
                        "recovery resume/rollback requires exactly one value after --confirm-plan."
                    )
                }
                let digest = arguments[index + 1].lowercased()
                guard digest.count == 64,
                      digest.allSatisfy({ $0.isHexDigit }) else {
                    throw CLIUsageError(
                        "recovery --confirm-plan requires the exact 64-character SHA-256 shown by recovery status."
                    )
                }
                confirmationPlanSHA256 = digest
                index += 2
            case "--timeout":
                guard operation != nil,
                      index + 1 < arguments.count,
                      let parsed = Int(arguments[index + 1]),
                      (1...RuntimeCommandTimeout.maximumSeconds).contains(parsed) else {
                    throw CLIUsageError(
                        "recovery resume/rollback --timeout must be between 1 and " +
                            "\(RuntimeCommandTimeout.maximumSeconds) seconds."
                    )
                }
                timeoutSeconds = parsed
                index += 2
            default:
                throw CLIUsageError(
                    "recovery supports inspection or the confirmed resume/rollback operations."
                )
            }
        }

        let action: RecoveryCLIAction
        switch operation {
        case nil:
            action = .inspect
        case "resume":
            guard let groupID, let confirmationPlanSHA256 else {
                throw CLIUsageError(
                    "recovery resume requires --group <uuid> and --confirm-plan <sha256>."
                )
            }
            action = .resume(
                groupID: groupID,
                confirmationPlanSHA256: confirmationPlanSHA256,
                timeoutSeconds: timeoutSeconds
            )
        case "rollback":
            guard let groupID, let confirmationPlanSHA256 else {
                throw CLIUsageError(
                    "recovery rollback requires --group <uuid> and --confirm-plan <sha256>."
                )
            }
            action = .rollback(
                groupID: groupID,
                confirmationPlanSHA256: confirmationPlanSHA256,
                timeoutSeconds: timeoutSeconds
            )
        default:
            preconditionFailure("Recovery parser admitted an unknown operation.")
        }

        return .recovery(
            action: action,
            stateDatabasePath: stateDatabasePath,
            projectName: projectName,
            output: output
        )
    }

    static func clusterRecoveryStatusCommand(arguments: [String]) throws -> CLICommand {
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
    static let helpText = """
      hostwright cluster init [--json | --output text|json]
      hostwright cluster recover status [--json | --output text|json]
      hostwright cluster recover release --confirm-recovery <uuid> [--acknowledge-offline <uuid>]
      hostwright cluster recover reauthorize --recovery <uuid> --node <uuid>
    """

    static func run(_ command: CLICommand, environment: CLIEnvironment) throws -> CLIRunResult {
        switch command {
        case .clusterInit(let output):
            return try ClusterInitCommand.run(output: output, environment: environment)
        case .clusterRecoveryStatus(let output):
            return try run(output: output, environment: environment)
        case .clusterRecoveryChange(let options):
            return try options.run(environment: environment)
        default:
            throw CLIUsageError("Use cluster init or cluster recover.")
        }
    }

    private static func run(output: CLIOutputFormat, environment: CLIEnvironment) throws -> CLIRunResult {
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
