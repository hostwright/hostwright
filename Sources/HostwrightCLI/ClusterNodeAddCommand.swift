import Foundation
import HostwrightCore

public struct ClusterNodeAddOptions: Equatable, Sendable {
    let name: String
    let address: String?
    package let rejoin: Bool

    static func parse(_ arguments: [String]) throws -> Self {
        let usage = "Use node add <name> --address <host:port> or node add <name> --rejoin [--address <host:port>]."
        guard arguments.indices.contains(2) else { throw CLIUsageError(usage) }
        let name = arguments[2].lowercased()
        guard name.wholeMatch(of: /[a-z0-9][a-z0-9._-]{0,252}/) != nil, name != "control" else { throw CLIUsageError(usage) }
        let flags = Array(arguments.dropFirst(3))
        let address: String?
        let rejoin: Bool
        switch flags {
        case ["--rejoin"]:
            (address, rejoin) = (nil, true)
        case let flags where flags.count == 2 && flags[0] == "--address":
            (address, rejoin) = (flags[1], false)
        case let flags where flags.count == 3 && flags[0] == "--rejoin" && flags[1] == "--address":
            (address, rejoin) = (flags[2], true)
        case let flags where flags.count == 3 && flags[0] == "--address" && flags[2] == "--rejoin":
            (address, rejoin) = (flags[1], true)
        default:
            throw CLIUsageError(usage)
        }
        if let address, !(1...512).contains(address.utf8.count) { throw CLIUsageError(usage) }
        return Self(name: name, address: address, rejoin: rejoin)
    }

    func run(environment: CLIEnvironment) throws -> CLIRunResult {
        let worker = rejoin ? environment.authorizedRejoinWorkerUUID : nil
        guard let issue = environment.issueClusterInvitation, !rejoin || worker != nil else {
            throw HostwrightDiagnostic(
                code: .daemonDenied,
                message: "Run node add from a terminal connected to an initialized control daemon."
            )
        }
        try issue(name, address, rejoin, worker)
        let action = rejoin ? "Re-enrollment invitation" : "Invitation"
        return CLIRunResult(standardOutput: "\(action) for \(name) expires in 15 minutes.\n")
    }
}
