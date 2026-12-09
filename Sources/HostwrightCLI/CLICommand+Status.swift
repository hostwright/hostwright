import HostwrightCore
import HostwrightRuntime

extension CLICommand {
    static func statusCommand(arguments: [String]) throws -> CLICommand {
        if arguments.dropFirst().first == "--cluster" {
            if arguments.dropFirst(2).first == "--project" {
                return .clusterProjectStatus(try ClusterProjectStatusOptions.parse(arguments))
            }
            return try nodeStatusCommand(arguments: ["node", "list"] + arguments.dropFirst(2))
        }
        var path: String?
        var stateDatabasePath: String?
        var output: CLIOutputFormat = .text
        var runtimeProvider: RuntimeProviderSelection = .automatic
        var runtimeProviderSelected = false
        var index = 1

        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--state-db":
                guard index + 1 < arguments.count else {
                    throw CLIUsageError("status requires a value after --state-db.")
                }
                stateDatabasePath = arguments[index + 1]
                index += 2
            case "--output":
                output = try parseOutputValue(arguments: arguments, index: index, commandName: "status")
                index += 2
            case "--runtime-provider":
                guard !runtimeProviderSelected, index + 1 < arguments.count,
                      let parsed = RuntimeProviderSelection(rawValue: arguments[index + 1]) else {
                    throw CLIUsageError("status accepts one --runtime-provider value: auto, apple-cli, or containerization.")
                }
                runtimeProvider = parsed
                runtimeProviderSelected = true
                index += 2
            default:
                guard !argument.hasPrefix("-") else {
                    throw CLIUsageError("status does not support flag '\(argument)'.")
                }
                guard path == nil else {
                    throw CLIUsageError("status accepts at most one manifest path.")
                }
                path = argument
                index += 1
            }
        }

        return .status(
            path: path ?? HostwrightIdentity.manifestFileName,
            stateDatabasePath: stateDatabasePath,
            output: output,
            runtimeProvider: runtimeProvider
        )
    }

}
