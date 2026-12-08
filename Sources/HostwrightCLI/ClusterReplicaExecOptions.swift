import Foundation
import HostwrightCore
import HostwrightRuntime
import HostwrightScheduler

public struct ClusterReplicaExecOptions: Equatable, Sendable {
    package static let operation = "cluster.exec"
    package let project: String
    package let service: String
    package let replica: Int
    package let arguments: [String]
    package let output: CLIOutputFormat

    static func parse(_ arguments: [String]) throws -> Self {
        let usage = CLIUsageError("Use hostwright exec <service> --cluster --project <name|uuid> [--replica <index>] [--json] -- <command> [args...].")
        guard let separator = arguments.firstIndex(of: "--"), separator > 1,
              arguments[1].wholeMatch(of: /[a-z0-9][a-z0-9-]{0,62}/) != nil else { throw usage }
        var cluster = false
        var project: String?
        var replica: Int?
        var output: CLIOutputFormat?
        var flags = arguments[2..<separator].makeIterator()
        while let flag = flags.next() {
            switch flag {
            case "--cluster" where !cluster:
                cluster = true
            case "--project" where project == nil:
                guard let value = flags.next(), UUID(uuidString: value) != nil || value.wholeMatch(of: /[a-z0-9][a-z0-9-]{0,62}/) != nil
                else { throw usage }
                project = value
            case "--replica" where replica == nil:
                guard let value = flags.next().flatMap(Int.init), (0..<SchedulerEngineLimits.absoluteMaxWorkloadCount).contains(value)
                else { throw usage }
                replica = value
            case "--json" where output == nil:
                output = .json
            case "--output" where output == nil:
                guard let value = flags.next(), let selected = CLIOutputFormat(rawValue: value) else { throw usage }
                output = selected
            default:
                throw usage
            }
        }
        let command = Array(arguments.dropFirst(separator + 1))
        guard cluster, let project else { throw usage }
        do { try AppleContainerInteractiveExecutor.validateReplicaExecArguments(command) }
        catch { throw usage }
        return Self(project: project, service: arguments[1], replica: replica ?? 0, arguments: command, output: output ?? .text)
    }

    func run(environment: CLIEnvironment) throws -> CLIRunResult {
        guard let execute = environment.executeClusterReplica, let caller = environment.clusterLifecycleCaller else {
            throw HostwrightDiagnostic(code: .daemonDenied, message: "Replica exec requires authenticated access to the cluster control daemon.")
        }
        return try hostwrightWaitForAsync { try await execute(self, caller) }
    }
}

extension CLICommand {
    static func interactiveCommand(arguments: [String]) throws -> Self {
        if arguments.first == "exec", arguments.prefix(while: { $0 != "--" }).contains("--cluster") {
            return .clusterReplicaExec(try ClusterReplicaExecOptions.parse(arguments))
        }
        return .interactive(options: try InteractiveCLIParser.parse(arguments: arguments))
    }
}

extension ClusterReplicaExecOptions {
    static let helpLines = """
      hostwright exec <service> [--manifest <path>] [--state-db <path>] [--runtime-provider <auto|apple-cli|containerization>] [--timeout <seconds>] [--tty|--no-tty] [--no-stdin] [--json|--output text|json] -- <command> [args...]
      hostwright exec <service> --cluster --project <name|uuid> [--replica <index>] [--json] -- <command> [args...]
    """
}
