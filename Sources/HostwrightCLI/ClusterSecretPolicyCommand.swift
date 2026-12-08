import Foundation
import HostwrightCore
import HostwrightState

extension CLICommand {
    static func clusterCommand(arguments: [String]) throws -> CLICommand {
        switch arguments.dropFirst().first {
        case "init": return try ClusterInitCommand.parse(arguments: arguments)
        case "events": return try eventsCommand(arguments: Array(arguments.dropFirst()), clusterOnly: true)
        case "recover": return try clusterRecoveryStatusCommand(arguments: arguments)
        case "policy" where arguments.dropFirst(2).first == "auto-replacement":
            return .clusterAutoReplacementPolicy(try ClusterAutoReplacementPolicyOptions.parse(arguments))
        case "policy": return .clusterSecretPolicy(try ClusterSecretPolicyOptions.parse(arguments))
        default: throw CLIUsageError("Use cluster init, cluster events, cluster recover, or cluster policy.")
        }
    }
}

public struct ClusterSecretPolicyOptions: Equatable, Sendable {
    let allowed: Bool
    let node: String
    let project: String?
    let output: CLIOutputFormat

    static let usage = "hostwright cluster policy secrets allow|deny --node <name|uuid> [--project <name|uuid>] [--json]"

    static func parse(_ arguments: [String]) throws -> Self {
        let invalid = CLIUsageError("Use \(usage).")
        guard arguments.count >= 4, arguments[2] == "secrets",
              ["allow", "deny"].contains(arguments[3]) else { throw invalid }
        var node: String?
        var project: String?
        var output = CLIOutputFormat.text
        var flags = arguments.dropFirst(4).makeIterator()
        while let flag = flags.next() {
            switch flag {
            case "--node" where node == nil:
                guard let value = flags.next() else { throw invalid }
                node = try CLICommand.validatedNodeIdentifier(value)
            case "--project" where project == nil:
                guard let value = flags.next() else { throw invalid }
                project = try CLICommand.validatedNodeIdentifier(value)
            case "--json" where output == .text:
                output = .json
            default:
                throw invalid
            }
        }
        guard let node else { throw invalid }
        return Self(allowed: arguments[3] == "allow", node: node, project: project, output: output)
    }

    func run(environment: CLIEnvironment) throws -> CLIRunResult {
        let unavailable = HostwrightDiagnostic(
            code: .daemonDenied, message: "Secret policy requires an authorized worker and project scope on an initialized control daemon."
        )
        guard let repository = environment.clusterNodeRoster?.secretPolicy,
              let scope = environment.authorizedClusterSecretPolicyScope,
              (project == nil) == (scope.projectUUID == nil) else { throw unavailable }
        do {
            try repository.set(allowed: allowed, scope: scope)
        } catch is CancellationError {
            throw CancellationError()
        } catch ClusterSecretPolicyError.targetUnavailable {
            throw unavailable
        } catch {
            throw HostwrightDiagnostic(code: .stateStoreUnavailable, message: "The daemon could not update the worker's secret policy.")
        }

        let nodeUUID = scope.nodeUUID.uuidString.lowercased()
        let projectUUID = scope.projectUUID?.uuidString.lowercased()
        if output == .json {
            var fields: [String: Any] = ["kind": "cluster.policy.secrets", "nodeUUID": nodeUUID, "allowed": allowed]
            if let projectUUID { fields["projectUUID"] = projectUUID }
            return CLIRunResult(standardOutput: CLIJSON.render(fields))
        }
        let projectScope = projectUUID.map { " for project \($0)" } ?? " for all projects"
        return CLIRunResult(standardOutput: "Secret policy \(allowed ? "allows" : "denies") worker \(nodeUUID)\(projectScope).\n")
    }
}
