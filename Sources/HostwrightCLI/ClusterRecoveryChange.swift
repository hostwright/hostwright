import Foundation
import HostwrightCore
import HostwrightState

public enum ClusterRecoveryChange: Equatable, Sendable {
    case release(recovery: UUID, offline: Set<UUID>)
    case reauthorize(recovery: UUID, node: UUID)

    static func parse(_ arguments: [String]) throws -> Self {
        if arguments.first == "release", arguments.count >= 3, arguments[1] == "--confirm-recovery",
           let recovery = UUID(uuidString: arguments[2]), (arguments.count - 3).isMultiple(of: 2) {
            var offline = Set<UUID>()
            for position in stride(from: 3, to: arguments.count, by: 2) {
                guard arguments[position] == "--acknowledge-offline", let node = UUID(uuidString: arguments[position + 1]),
                      offline.insert(node).inserted else { throw usage }
            }
            return .release(recovery: recovery, offline: offline)
        }
        if arguments.count == 5, arguments[0] == "reauthorize", arguments[1] == "--recovery", arguments[3] == "--node",
           let recovery = UUID(uuidString: arguments[2]), let node = UUID(uuidString: arguments[4]) {
            return .reauthorize(recovery: recovery, node: node)
        }
        throw usage
    }

    private static var usage: CLIUsageError {
        CLIUsageError("Use cluster recover release --confirm-recovery <uuid> [--acknowledge-offline <uuid>] or cluster recover reauthorize --recovery <uuid> --node <uuid>.")
    }

    func run(environment: CLIEnvironment) throws -> CLIRunResult {
        guard environment.authorizedClusterRecoveryChange == self,
              let change = environment.clusterRecoveryChange else {
            throw HostwrightDiagnostic(code: .daemonDenied, message: "This recovery command requires cluster administration on the control daemon.")
        }
        let epoch: Int64
        do { epoch = try change(self) }
        catch ClusterRestoreReleaseError.incompleteInventory {
            throw HostwrightDiagnostic(code: .confirmationMismatch, message: "Inventory is incomplete or the offline acknowledgments differ from the current recovery status.")
        } catch ClusterRestoreReleaseError.unavailableWorker {
            throw HostwrightDiagnostic(code: .daemonDenied, message: "This worker has no terminal inventory receipt for its current enrolled identity.")
        } catch {
            throw HostwrightDiagnostic(code: .daemonUnavailable, message: "The exact recovery and original cluster authority are unavailable.")
        }
        switch self {
        case .release:
            return CLIRunResult(standardOutput: "Released the restore hold at membership epoch \(epoch).\n")
        case .reauthorize(_, let node):
            return CLIRunResult(standardOutput: "Reauthorized worker \(node.uuidString.lowercased()) at membership epoch \(epoch).\n")
        }
    }
}
