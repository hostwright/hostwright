import Foundation
import HostwrightCore
import HostwrightScheduler
import HostwrightState

public struct ClusterNodeMetadataOptions: Equatable, Sendable {
    enum Change: Equatable, Sendable {
        case labelsOrTaints(ClusterNodeMetadataChange)
        case cordon(Bool)
    }

    let identifier: String
    let change: Change
    let output: CLIOutputFormat

    static func parse(_ arguments: [String]) throws -> Self {
        var fields = Array(arguments.dropFirst())
        if let action = fields.first, action == "cordon" || action == "uncordon" {
            let usage = CLIUsageError("Use node cordon or node uncordon with one node name or UUID.")
            guard fields.indices.contains(1) else { throw usage }
            let identifier = try CLICommand.validatedNodeIdentifier(fields[1])
            let output: CLIOutputFormat
            switch Array(fields.dropFirst(2)) {
            case [], ["--output", "text"]: output = .text
            case ["--json"], ["--output", "json"]: output = .json
            default: throw usage
            }
            return Self(identifier: identifier, change: .cordon(action == "cordon"), output: output)
        }
        let output: CLIOutputFormat = fields.last == "--json" ? .json : .text
        if output == .json { fields.removeLast() }
        let usage = CLIUsageError(
            "Use node label <name|uuid> set <key> <value>, node label <name|uuid> remove <key>, "
                + "node taint <name|uuid> set <key> <effect> [--value <value>], "
                + "or node taint <name|uuid> remove <key> <effect>."
        )
        guard fields.count >= 4 else { throw usage }
        let identifier = try CLICommand.validatedNodeIdentifier(fields[1])
        let key = fields[3]
        let change: ClusterNodeMetadataChange
        switch (fields[0], fields[2], fields.count) {
        case ("label", "set", 5): change = .label(key: key, value: fields[4])
        case ("label", "remove", 4): change = .label(key: key, value: nil)
        case ("taint", "set", let count) where count == 5 || (count == 7 && fields[5] == "--value"):
            guard let effect = TaintEffect(rawValue: fields[4]) else { throw invalidEffect() }
            do {
                change = .setTaint(try NodeTaint(key: key, value: fields.count == 7 ? fields[6] : nil, effect: effect))
            } catch {
                throw CLIUsageError("Taint keys and values must be valid scheduler metadata.")
            }
        case ("taint", "remove", 5):
            guard let effect = TaintEffect(rawValue: fields[4]) else { throw invalidEffect() }
            change = .removeTaint(key: key, effect: effect)
        default: throw usage
        }
        return Self(identifier: identifier, change: .labelsOrTaints(change), output: output)
    }

    private static func invalidEffect() -> CLIUsageError {
        CLIUsageError("Taint effects must be no-schedule or no-execute.")
    }

    func run(environment: CLIEnvironment) throws -> CLIRunResult {
        let denied = HostwrightDiagnostic(
            code: .daemonDenied, message: "Node metadata changes require an authorized node on the initialized control daemon."
        )
        guard let repository = environment.clusterNodeRoster?.metadata,
              let node = environment.authorizedClusterNodeMetadataTarget else { throw denied }
        let id = node.uuidString.lowercased()
        do {
            switch change {
            case .cordon(let cordoned):
                try repository.setCordoned(cordoned, to: node)
                if output == .json {
                    let kind = cordoned ? "node.cordon" : "node.uncordon"
                    return CLIRunResult(standardOutput: CLIJSON.render(["kind": kind, "nodeUUID": id, "cordoned": cordoned]))
                }
                return CLIRunResult(standardOutput: "\(cordoned ? "Cordoned" : "Uncordoned") node \(id).\n")
            case .labelsOrTaints(let change):
                try repository.apply(change, to: node)
                let kind = if case .label = change { "node.label" } else { "node.taint" }
                if output == .json { return CLIRunResult(standardOutput: CLIJSON.render(["kind": kind, "nodeUUID": id])) }
                return CLIRunResult(standardOutput: "Updated metadata for node \(id).\n")
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch ClusterNodeMetadataError.drainInProgress {
            throw HostwrightDiagnostic(code: .daemonConflict, message: "Finish the confirmed drain before uncordoning its source worker.")
        } catch ClusterNodeMetadataError.targetUnavailable {
            throw denied
        } catch ClusterNodeMetadataError.reservedKey {
            throw CLIUsageError("The hostwright.io/ prefix is reserved for system labels and taints.")
        } catch ClusterNodeMetadataError.metadataTooLarge {
            throw CLIUsageError("The labels and taints exceed the node metadata size limit.")
        } catch is SchedulerValidationError {
            throw CLIUsageError("Label and taint keys and values must be valid scheduler metadata.")
        } catch {
            throw HostwrightDiagnostic(code: .stateStoreUnavailable, message: "The daemon could not update node metadata.")
        }
    }
}
