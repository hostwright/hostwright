import Foundation
import HostwrightCore
import HostwrightScheduler
import HostwrightState

public struct ClusterNodeMetadataOptions: Equatable, Sendable {
    let identifier: String
    let change: ClusterNodeMetadataChange
    let output: CLIOutputFormat

    static func parse(_ arguments: [String]) throws -> Self {
        var fields = Array(arguments.dropFirst())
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
        return Self(identifier: identifier, change: change, output: output)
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
        do {
            try repository.apply(change, to: node)
        } catch is CancellationError {
            throw CancellationError()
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

        let id = node.uuidString.lowercased()
        let kind: String
        if case .label = change { kind = "node.label" } else { kind = "node.taint" }
        if output == .json { return CLIRunResult(standardOutput: CLIJSON.render(["kind": kind, "nodeUUID": id])) }
        return CLIRunResult(standardOutput: "Updated metadata for node \(id).\n")
    }
}
