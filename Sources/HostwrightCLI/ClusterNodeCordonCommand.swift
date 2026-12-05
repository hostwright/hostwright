import Foundation
import HostwrightCore
import HostwrightState

public struct ClusterNodeCordonOptions: Equatable, Sendable {
    let identifier: String
    let cordoned: Bool
    let output: CLIOutputFormat

    static func parse(_ arguments: [String]) throws -> Self {
        let usage = CLIUsageError("Use node cordon or node uncordon with one node name or UUID.")
        guard arguments.indices.contains(2) else { throw usage }
        let identifier = try CLICommand.validatedNodeIdentifier(arguments[2])
        let output: CLIOutputFormat
        switch Array(arguments.dropFirst(3)) {
        case [], ["--output", "text"]: output = .text
        case ["--json"], ["--output", "json"]: output = .json
        default: throw usage
        }
        return Self(identifier: identifier, cordoned: arguments[1] == "cordon", output: output)
    }

    func run(environment: CLIEnvironment) throws -> CLIRunResult {
        let denied = HostwrightDiagnostic(code: .daemonDenied, message: "Cordon requires an authorized node on the control daemon.")
        guard let roster = environment.clusterNodeRoster, let node = environment.authorizedCordonNodeUUID else { throw denied }
        do {
            try roster.setCordoned(cordoned, node: node)
        } catch ClusterNodeCordonError.targetUnavailable {
            throw denied
        }
        let id = node.uuidString.lowercased()
        if output == .json {
            return CLIRunResult(standardOutput: CLIJSON.render([
                "kind": cordoned ? "node.cordon" : "node.uncordon", "nodeUUID": id, "cordoned": cordoned,
            ]))
        }
        return CLIRunResult(standardOutput: "\(cordoned ? "Cordoned" : "Uncordoned") node \(id).\n")
    }
}
