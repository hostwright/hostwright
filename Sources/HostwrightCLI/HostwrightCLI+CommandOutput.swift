import HostwrightCore

extension CLICommand {
    public static func outputFormatHint(arguments: [String]) -> CLIOutputFormat? {
        if arguments.contains("--json") {
            return .json
        }
        guard let outputIndex = arguments.firstIndex(of: "--output"),
              arguments.indices.contains(arguments.index(after: outputIndex))
        else {
            return nil
        }
        return CLIOutputFormat(rawValue: arguments[arguments.index(after: outputIndex)])
    }
}

extension HostwrightCLI {
    public static func usageFailure(
        _ error: CLIUsageError,
        output: CLIOutputFormat = .text
    ) -> CLIRunResult {
        failure(
            code: .commandUsage,
            message: "\(error.message)\n\n\(helpText)",
            output: output
        )
    }

    public static func diagnosticFailure(
        _ diagnostic: HostwrightDiagnostic,
        output: CLIOutputFormat = .text
    ) -> CLIRunResult {
        failure(code: diagnostic.code, message: diagnostic.message, output: output)
    }
}
