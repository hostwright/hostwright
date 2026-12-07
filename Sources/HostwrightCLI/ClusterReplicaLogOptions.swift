import Foundation
import HostwrightCore
import HostwrightScheduler
import HostwrightState

public struct ClusterReplicaLogOptions: Equatable, Sendable {
    package static let operation = "cluster.logs"
    package let project: String
    package let service: String
    package let replica: Int
    package let tail: Int
    package let output: CLIOutputFormat

    static func parse(_ arguments: [String]) throws -> Self {
        let usage = CLIUsageError(
            "Use hostwright logs <service> --cluster --project <name|uuid> [--replica <index>] [--tail <lines>] [--json]."
        )
        guard arguments.indices.contains(1),
              arguments[1].wholeMatch(of: /[a-z0-9][a-z0-9-]{0,62}/) != nil else { throw usage }
        var cluster = false
        var project: String?
        var replica: Int?
        var tail: Int?
        var output: CLIOutputFormat?
        var flags = arguments.dropFirst(2).makeIterator()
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
            case "--tail" where tail == nil:
                guard let value = flags.next().flatMap(Int.init), (1...ClusterReplicaLogTail.maximumLines).contains(value)
                else { throw usage }
                tail = value
            case "--json" where output == nil:
                output = .json
            case "--output" where output == nil:
                guard let value = flags.next(), let selected = CLIOutputFormat(rawValue: value) else { throw usage }
                output = selected
            default:
                throw usage
            }
        }
        guard cluster, let project else { throw usage }
        return Self(project: project, service: arguments[1], replica: replica ?? 0, tail: tail ?? 100, output: output ?? .text)
    }

    func run(environment: CLIEnvironment) throws -> CLIRunResult {
        guard let read = environment.readClusterReplicaLogs, let caller = environment.clusterLifecycleCaller else {
            throw HostwrightDiagnostic(code: .daemonDenied, message: "Replica logs require authenticated access to the cluster control daemon.")
        }
        return try hostwrightWaitForAsync { try await read(self, caller) }
    }
}
