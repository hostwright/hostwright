import HostwrightCore
import HostwrightRuntime

extension CLICommand {
    static func logsCommand(arguments: [String]) throws -> CLICommand {
        if arguments.contains("--cluster") {
            return .clusterReplicaLogs(try ClusterReplicaLogOptions.parse(arguments))
        }
        guard arguments.count >= 2 else {
            throw CLIUsageError("logs requires a service name.")
        }

        let serviceName = arguments[1]
        guard !serviceName.hasPrefix("-") else {
            throw CLIUsageError("logs requires a service name before flags.")
        }

        var path: String?
        var tail = 100
        var stateDatabasePath: String?
        var follows = false
        var runtimeProvider = RuntimeProviderSelection.automatic
        var runtimeProviderSelected = false
        var timeoutSeconds = 300
        var timeoutSelected = false
        var output = CLIOutputFormat.text
        var outputSelected = false
        var index = 2

        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--follow":
                guard !follows else {
                    throw CLIUsageError("logs accepts --follow once.")
                }
                follows = true
                index += 1
            case "--tail":
                guard index + 1 < arguments.count, let parsed = Int(arguments[index + 1]), parsed > 0 else {
                    throw CLIUsageError("logs requires a positive integer after --tail.")
                }
                tail = min(parsed, 1_000)
                index += 2
            case "--state-db":
                guard index + 1 < arguments.count else {
                    throw CLIUsageError("logs requires a value after --state-db.")
                }
                stateDatabasePath = arguments[index + 1]
                index += 2
            case "--runtime-provider":
                guard !runtimeProviderSelected,
                      index + 1 < arguments.count,
                      let selected = RuntimeProviderSelection(
                          rawValue: arguments[index + 1]
                      ) else {
                    throw CLIUsageError(
                        "logs --runtime-provider requires auto, apple-cli, or containerization."
                    )
                }
                runtimeProvider = selected
                runtimeProviderSelected = true
                index += 2
            case "--timeout":
                guard !timeoutSelected,
                      index + 1 < arguments.count,
                      let selected = Int(arguments[index + 1]),
                      (1...LifecycleCLIParser.maximumTimeoutSeconds).contains(selected) else {
                    throw CLIUsageError(
                        "logs --timeout must be between 1 and \(LifecycleCLIParser.maximumTimeoutSeconds) seconds."
                    )
                }
                timeoutSeconds = selected
                timeoutSelected = true
                index += 2
            case "--json":
                guard !outputSelected else {
                    throw CLIUsageError("logs accepts one output selector.")
                }
                output = .json
                outputSelected = true
                index += 1
            case "--output":
                guard !outputSelected,
                      index + 1 < arguments.count,
                      let selected = CLIOutputFormat(rawValue: arguments[index + 1]) else {
                    throw CLIUsageError("logs --output supports only text or json.")
                }
                output = selected
                outputSelected = true
                index += 2
            default:
                guard !argument.hasPrefix("-") else {
                    throw CLIUsageError("logs does not support flag '\(argument)'.")
                }
                guard path == nil else {
                    throw CLIUsageError("logs accepts at most one manifest path.")
                }
                path = argument
                index += 1
            }
        }

        if follows {
            return .interactive(
                options: InteractiveCLIOptions(
                    command: .logsFollow,
                    manifestPath: path ?? HostwrightIdentity.manifestFileName,
                    serviceName: serviceName,
                    stateDatabasePath: stateDatabasePath,
                    runtimeProvider: runtimeProvider,
                    timeoutSeconds: timeoutSeconds,
                    output: output,
                    terminal: false,
                    forwardsStandardInput: false,
                    tail: tail
                )
            )
        }
        guard !timeoutSelected, !outputSelected else {
            throw CLIUsageError(
                "logs timeout and output selectors require --follow."
            )
        }
        return .logs(
            serviceName: serviceName,
            path: path ?? HostwrightIdentity.manifestFileName,
            tail: tail,
            stateDatabasePath: stateDatabasePath,
            runtimeProvider: runtimeProvider
        )
    }
}
