import Foundation
import HostwrightCore
import HostwrightState

public enum NodeStatusCLIAction: Equatable, Sendable {
    case list(after: String?)
    case show(identifier: String)
}

extension CLICommand {
    static func nodeStatusCommand(arguments: [String]) throws -> CLICommand {
        var fields = Array(arguments.dropFirst())
        let output: CLIOutputFormat
        if fields.last == "--json" {
            fields.removeLast()
            output = .json
        } else if fields.count >= 2, fields[fields.count - 2] == "--output",
                  let format = fields.last.flatMap(CLIOutputFormat.init(rawValue:)) {
            fields.removeLast(2)
            output = format
        } else {
            output = .text
        }

        let action: NodeStatusCLIAction
        switch fields.first {
        case "list" where fields.count == 1:
            action = .list(after: nil)
        case "list" where fields.count == 3 && fields[1] == "--after":
            action = .list(after: try validatedNodeIdentifier(fields[2]))
        case "show" where fields.count == 2:
            action = .show(identifier: try validatedNodeIdentifier(fields[1]))
        default:
            throw CLIUsageError("Expected node list [--after <name>] or node show <name|uuid> [--json|--output text|json].")
        }
        return .nodeStatus(action: action, output: output)
    }

    static func validatedNodeIdentifier(_ value: String) throws -> String {
        guard value.range(of: "^[A-Za-z0-9][A-Za-z0-9._-]{0,252}$", options: .regularExpression) != nil,
              !value.contains(where: \.isNewline) else {
            throw CLIUsageError("Node names and UUIDs must contain 1–253 letters, digits, dots, underscores, or hyphens.")
        }
        return value
    }
}

enum NodeStatusCommand {
    static func run(_ action: NodeStatusCLIAction, output: CLIOutputFormat, environment: CLIEnvironment) throws -> CLIRunResult {
        guard let repository = environment.clusterNodeRoster else {
            throw HostwrightDiagnostic(code: .daemonDenied, message: "Run node status commands against a local control daemon.")
        }
        do {
            switch action {
            case .list(let after):
                let page = try repository.list(after: after)
                if output == .json {
                    return CLIRunResult(standardOutput: CLIJSON.codable(NodeListOutput(nodes: page.nodes, nextName: page.nextName)))
                }
                var lines = page.nodes.map { node in
                    "\(node.name)  \(node.role.rawValue)  \(node.condition)  \(node.nodeUUID.uuidString.lowercased())  \(capacityLabel(node))"
                }
                if lines.isEmpty { lines.append("No cluster nodes.") }
                if let next = page.nextName { lines.append("Next page: hostwright node list --after \(next)") }
                return CLIRunResult(standardOutput: lines.joined(separator: "\n") + "\n")

            case .show(let identifier):
                guard let node = try repository.load(nameOrUUID: identifier) else {
                    throw HostwrightDiagnostic(code: .daemonUnavailable, message: "The selected cluster node was not found.")
                }
                if output == .json {
                    return CLIRunResult(standardOutput: CLIJSON.codable(NodeShowOutput(node: node)))
                }
                var lines = [
                    node.name,
                    "Node UUID: \(node.nodeUUID.uuidString.lowercased())",
                    "Role: \(node.role.rawValue)",
                    "Condition: \(node.condition)",
                    "Cordoned: \(node.cordoned)",
                    capacityLabel(node)
                ]
                if let capacity = node.capacity {
                    lines.append("Pressure observed: \(capacity.pressure.observedAt)")
                }
                if let heartbeat = node.lastHeartbeatAtMilliseconds {
                    let date = Date(timeIntervalSince1970: Double(heartbeat) / 1_000)
                    lines.append("Last heartbeat: \(ISO8601DateFormatter().string(from: date))")
                }
                if let labels = node.labels, !labels.isEmpty {
                    let entries = labels.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
                    lines.append("Labels: \(entries.joined(separator: ", "))")
                }
                if let taints = node.taints, !taints.isEmpty {
                    let entries = taints.map { taint in
                        let keyValue = taint.value.map { "\(taint.key)=\($0)" } ?? taint.key
                        return "\(keyValue):\(taint.effect.rawValue)"
                    }
                    lines.append("Taints: \(entries.joined(separator: ", "))")
                }
                return CLIRunResult(standardOutput: lines.joined(separator: "\n") + "\n")
            }
        } catch let diagnostic as HostwrightDiagnostic {
            throw diagnostic
        } catch {
            throw HostwrightDiagnostic(code: .stateStoreUnavailable, message: "The daemon could not read verified cluster node status.")
        }
    }

    private static func capacityLabel(_ node: ClusterNodeStatusRecord) -> String {
        guard let report = node.capacity else { return "Capacity unavailable" }
        let capacity = report.capacity.capacity
        return "Capacity \(node.capacityStatus.rawValue): \(capacity["cpu"]) CPU, \(capacity["memory"]) memory bytes, pressure \(report.pressure.posture.pressure.rawValue)"
    }

    private struct NodeListOutput: Encodable {
        let kind = "node.list"
        let nodes: [ClusterNodeStatusRecord]
        let nextName: String?
    }

    private struct NodeShowOutput: Encodable {
        let kind = "node.show"
        let node: ClusterNodeStatusRecord
    }
}
