import Foundation
import HostwrightCore

package struct ClusterWorkerJoinResult: Sendable {
    package let clusterUUID: UUID
    package let nodeUUID: UUID
    package let nodeName: String
    package let membershipEpoch: Int64

    package init(clusterUUID: UUID, nodeUUID: UUID, nodeName: String, membershipEpoch: Int64) {
        self.clusterUUID = clusterUUID
        self.nodeUUID = nodeUUID
        self.nodeName = nodeName
        self.membershipEpoch = membershipEpoch
    }
}

enum ClusterWorkerJoinCommand {
    static let nodeHelpText = """
      hostwright cluster policy auto-replacement status|enable|disable [--json]
      hostwright node drain <name|uuid> --project <uuid> --replacement-plan [--json]
      hostwright cluster events --node <uuid> [--cursor <token>] [--limit <count>] [--json]
      hostwright cluster policy secrets allow|deny --node <name|uuid> [--project <name|uuid>] [--json]
      hostwright node add <name> (--address <host:port> | --rejoin [--address <host:port>])
      hostwright node join [--rejoin] [--json | --output text|json]
      hostwright node remove <name|uuid> [--json]
      hostwright node reset (--dry-run | --confirm-plan <sha256>) [--json]
      hostwright node list [--after <name>] [--json|--output text|json]
      hostwright node show <name|uuid> [--json|--output text|json]
      hostwright node cordon|uncordon <name|uuid> [--json]
      hostwright node drain <name|uuid> --project <uuid> --dry-run [--json]
      hostwright node label <name|uuid> set <key> <value> [--json]
      hostwright node label <name|uuid> remove <key> [--json]
      hostwright node taint <name|uuid> set <key> <effect> [--value <value>] [--json]
      hostwright node taint <name|uuid> remove <key> <effect> [--json]
    """

    static func run(_ command: CLICommand, environment: CLIEnvironment) throws -> CLIRunResult {
        switch command {
        case .nodeAdd(let options): return try options.run(environment: environment)
        case .nodeJoin(let rejoin, let output): return try run(rejoin: rejoin, output: output, environment: environment)
        case .nodeMetadata(let options): return try options.run(environment: environment)
        case .nodeDrainPreview(let options): return try options.run(environment: environment)
        case .clusterAutoReplacementPolicy(let options): return try options.run(environment: environment)
        case .clusterSecretPolicy(let options): return try options.run(environment: environment)
        case .clusterProjectStatus(let options): return try options.run(environment: environment)
        case .clusterReplicaLogs(let options): return try options.run(environment: environment)
        case .clusterReplicaExec(let options): return try options.run(environment: environment)
        case .clusterWorkerEvents(let options): return try options.run(environment: environment)
        case .nodeStatus(let action, let output):
            return try NodeStatusCommand.run(action, output: output, environment: environment)
        default:
            throw CLIUsageError("Expected a node command.")
        }
    }

    static func run(rejoin: Bool, output: CLIOutputFormat, environment: CLIEnvironment) throws -> CLIRunResult {
        guard let join = environment.joinClusterWorker else {
            throw HostwrightDiagnostic(
                code: .daemonDenied,
                message: "Run node join through the authenticated local API of a worker daemon with enrollment configured."
            )
        }
        let membership: ClusterWorkerJoinResult
        do {
            membership = try hostwrightWaitForAsync {
                var invitation = try environment.readSecretInput()
                defer { invitation.resetBytes(in: invitation.startIndex..<invitation.endIndex) }
                return try await join(invitation, rejoin)
            }
        } catch is CancellationError {
            throw HostwrightDiagnostic(code: .secretCancelled, message: "Worker enrollment was cancelled.")
        } catch let diagnostic as HostwrightDiagnostic {
            throw diagnostic
        } catch {
            throw HostwrightDiagnostic(
                code: .daemonDenied,
                message: "Worker enrollment failed. Retry node join with the same unexpired invitation."
            )
        }
        let cluster = membership.clusterUUID.uuidString.lowercased()
        let node = membership.nodeUUID.uuidString.lowercased()
        if output == .json {
            return CLIRunResult(standardOutput: CLIJSON.render([
                "kind": "node.join",
                "clusterUUID": cluster,
                "nodeUUID": node,
                "membershipEpoch": membership.membershipEpoch,
                "rejoined": rejoin,
            ]))
        }
        let action = rejoin ? "Rejoined" : "Joined"
        return CLIRunResult(standardOutput: "\(action) cluster \(cluster) as \(membership.nodeName) (\(node)).\n")
    }
}

extension CLICommand {
    static func clusterNodeCommand(arguments: [String]) throws -> CLICommand {
        switch arguments.dropFirst().first {
        case "add": return .nodeAdd(try ClusterNodeAddOptions.parse(arguments))
        case "join": return try nodeJoinCommand(arguments: arguments)
        case "remove": return .nodeRemove(try ClusterNodeRemoveOptions.parse(arguments))
        case "reset": return .nodeReset(try ClusterWorkerResetOptions.parse(arguments))
        case "drain": return .nodeDrainPreview(try ClusterNodeDrainPreviewOptions.parse(arguments))
        case "label", "taint", "cordon", "uncordon": return .nodeMetadata(try ClusterNodeMetadataOptions.parse(arguments))
        default: return try nodeStatusCommand(arguments: arguments)
        }
    }

    static func nodeJoinCommand(arguments: [String]) throws -> CLICommand {
        let rejoin = arguments.dropFirst(2).first == "--rejoin"
        let offset = rejoin ? 3 : 2
        switch Array(arguments.dropFirst(offset)) {
        case []: return .nodeJoin(rejoin: rejoin, output: .text)
        case ["--json"]: return .nodeJoin(rejoin: rejoin, output: .json)
        case ["--output", "text"]: return .nodeJoin(rejoin: rejoin, output: .text)
        case ["--output", "json"]: return .nodeJoin(rejoin: rejoin, output: .json)
        default:
            throw CLIUsageError("Use node join [--output text|json] and enter the invitation through protected stdin.")
        }
    }
}
