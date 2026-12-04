public enum SchedulerCLIAction: String, CaseIterable, Equatable, Sendable {
    case status
    case plan
    case simulate
    case explain
    case apply
    case release
}

public enum SchedulerCLIRequestSource: Equatable, Sendable {
    case file(path: String)
    case standardInput
}

public struct SchedulerCLIOptions: Equatable, Sendable {
    public let action: SchedulerCLIAction
    public let requestSource: SchedulerCLIRequestSource
    public let output: CLIOutputFormat

    public init(
        action: SchedulerCLIAction,
        requestSource: SchedulerCLIRequestSource,
        output: CLIOutputFormat
    ) {
        self.action = action
        self.requestSource = requestSource
        self.output = output
    }
}
