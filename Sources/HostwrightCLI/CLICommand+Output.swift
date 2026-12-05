extension CLICommand {
    static func parseOutputValue(arguments: [String], index: Int, commandName: String) throws -> CLIOutputFormat {
        guard index + 1 < arguments.count else {
            throw CLIUsageError("\(commandName) requires a value after --output.")
        }
        guard let output = CLIOutputFormat(rawValue: arguments[index + 1]) else {
            throw CLIUsageError("\(commandName) --output supports only 'text' or 'json'.")
        }
        return output
    }
}
