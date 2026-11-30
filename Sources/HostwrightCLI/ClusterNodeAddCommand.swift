import Foundation
import HostwrightCore

public struct ClusterNodeAddOptions: Equatable, Sendable {
    let name: String
    let address: String

    static func parse(_ arguments: [String]) throws -> Self {
        let usage = "Use node add <name> --address <host:port>."
        guard arguments.count == 5, arguments[3] == "--address" else { throw CLIUsageError(usage) }
        let name = arguments[2].lowercased()
        let address = arguments[4]
        guard name.wholeMatch(of: /[a-z0-9][a-z0-9._-]{0,252}/) != nil,
              name != "control", (1...512).contains(address.utf8.count) else { throw CLIUsageError(usage) }
        return Self(name: name, address: address)
    }

    func run(environment: CLIEnvironment) throws -> CLIRunResult {
        guard let issue = environment.issueClusterInvitation else {
            throw HostwrightDiagnostic(
                code: .daemonDenied,
                message: "Run node add from a terminal connected to an initialized control daemon."
            )
        }
        try issue(name, address)
        return CLIRunResult(standardOutput: "Invitation for \(name) expires in 15 minutes.\n")
    }
}
