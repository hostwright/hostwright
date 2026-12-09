import Foundation
import HostwrightCore
import HostwrightState

enum ClusterInitCommand {
    static func parse(arguments: [String]) throws -> CLICommand {
        if arguments.count == 2 { return .clusterInit(output: .text) }
        if Array(arguments.dropFirst(2)) == ["--json"] { return .clusterInit(output: .json) }
        guard arguments.count == 4, arguments[2] == "--output" else {
            throw CLIUsageError("cluster init accepts only --json or --output text|json.")
        }
        return .clusterInit(output: try CLICommand.parseOutputValue(arguments: arguments, index: 2, commandName: "cluster init"))
    }

    static func run(output: CLIOutputFormat, environment: CLIEnvironment) throws -> CLIRunResult {
        guard let initialize = environment.initializeCluster else {
            throw HostwrightDiagnostic(
                code: .daemonDenied,
                message: "Run cluster init against a local daemon configured with --role control."
            )
        }
        let identity: ClusterControlIdentity
        do {
            identity = try initialize()
        } catch let error as ClusterIdentityBootstrapError {
            let code: HostwrightErrorCode
            switch error {
            case .workerMembership, .recoveryHold:
                code = .daemonDenied
            case .unboundCredentials, .credentialsUnavailable, .invalidCredential, .conflictingStandaloneReplica:
                code = .daemonConflict
            }
            throw HostwrightDiagnostic(code: code, message: error.description)
        } catch let error as StateStoreError {
            throw HostwrightDiagnostic(code: .stateStoreUnavailable, message: String(describing: error))
        }

        let clusterUUID = identity.clusterUUID.uuidString.lowercased()
        let nodeUUID = identity.controlNodeUUID.uuidString.lowercased()
        if output == .json {
            return CLIRunResult(standardOutput: CLIJSON.render([
                "kind": "cluster.init",
                "clusterUUID": clusterUUID,
                "controlNodeUUID": nodeUUID,
                "authorityFingerprintSHA256": identity.authorityFingerprintSHA256,
                "certificateGeneration": identity.certificateGeneration,
                "created": identity.created
            ]))
        }
        let summary = identity.created ? "Cluster initialized" : "Cluster already initialized"
        return CLIRunResult(standardOutput: """
        \(summary)
        Cluster UUID: \(clusterUUID)
        Control node UUID: \(nodeUUID)
        CA SHA-256: \(identity.authorityFingerprintSHA256)

        """)
    }
}
