public enum ClusterOperatorHelpTopic: Equatable, Sendable {
    case cluster, node, status, explain

    static let statusCommand = "hostwright status --cluster [--after <node-name> | --project <uuid> [--from-replica <offset>]] [--json|--output text|json]"
    static let clusterCommands = """
    \(ClusterRecoveryStatusCommand.helpText)
      hostwright cluster events [--state-db <path>] [--type <event>] [--limit <1...1000>] [--cursor beginning|<token>] [--output text|json]
      hostwright cluster events --node <uuid> [--cursor <token>] [--limit <count>] [--json]
      \(ClusterSecretPolicyOptions.usage)
      hostwright cluster policy auto-replacement status|enable|disable [--json]
      \(statusCommand)
      hostwright logs <service> --cluster --project <name|uuid> [--replica <index>] [--tail <lines>] [--json]
      hostwright exec <service> --cluster --project <name|uuid> [--replica <index>] [--json] -- <command> [args...]
    """
    static let explainCommand = "hostwright explain placement <service> [--config <manifest>] [--from-replica <index>] [--input-digest <sha256>] [--json|--output text|json]"

    init?(arguments: [String]) {
        guard let flag = arguments.last, flag == "--help" || flag == "-h" else { return nil }
        switch Array(arguments.dropLast()) {
        case ["cluster"]: self = .cluster
        case ["node"]: self = .node
        case ["status", "--cluster"]: self = .status
        case ["explain"], ["explain", "placement"]: self = .explain
        default: return nil
        }
    }

    var text: String {
        switch self {
        case .cluster:
            return """
            \(Self.clusterCommands)

            Initialize, inspect, and recover cluster state through the local authenticated control daemon.
            """
        case .node:
            return """
            \(ClusterWorkerJoinCommand.nodeHelpText)

            To apply a drain, confirm the plan hash for the exact project. Cordon leaves existing assignments running.
            """
        case .status:
            return """
            \(Self.statusCommand)

            Read the node roster, or select a project to see its confirmed placement and available worker observations.
            """
        case .explain:
            return """
            \(Self.explainCommand)

            Read placement decisions for the selected service.
            """
        }
    }
}
