import Foundation
import HostwrightCore

public struct ClusterProjectStatusOptions: Equatable, Sendable {
    package static let operation = "status.cluster.project"
    package let project: UUID
    package let fromReplica: Int
    package let output: CLIOutputFormat

    static func parse(_ arguments: [String]) throws -> Self {
        let invalid = CLIUsageError("Use hostwright status --cluster --project <uuid> [--from-replica <offset>] [--json|--output text|json].")
        guard arguments.count >= 4, arguments[2] == "--project", let project = UUID(uuidString: arguments[3]) else {
            throw invalid
        }
        var offset: Int?
        var output: CLIOutputFormat?
        var flags = arguments.dropFirst(4).makeIterator()
        while let flag = flags.next() {
            switch flag {
            case "--from-replica" where offset == nil:
                guard let value = flags.next(), let parsed = Int(value), parsed >= 0 else { throw invalid }
                offset = parsed
            case "--json" where output == nil:
                output = .json
            case "--output" where output == nil:
                guard let value = flags.next(), let parsed = CLIOutputFormat(rawValue: value) else { throw invalid }
                output = parsed
            default:
                throw invalid
            }
        }
        return Self(project: project, fromReplica: offset ?? 0, output: output ?? .text)
    }

    func run(environment: CLIEnvironment) throws -> CLIRunResult {
        guard let query = environment.clusterProjectStatus, let caller = environment.clusterLifecycleCaller else {
            throw HostwrightDiagnostic(code: .daemonDenied, message: "Cluster project status requires authenticated access to the control daemon.")
        }
        return try hostwrightWaitForAsync { try await query(self, caller) }
    }
}
