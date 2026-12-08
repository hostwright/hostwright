import Foundation
import HostwrightCore

public struct ClusterNodeDrainPreviewOptions: Equatable, Sendable {
    package let identifier: String
    package let projectUUID: UUID
    package let output: CLIOutputFormat
    package let confirmation: String?
    package let replacementPlan: Bool

    static func parse(_ arguments: [String]) throws -> Self {
        let usage = CLIUsageError("Use node drain <name|uuid> --project <uuid> (--dry-run|--confirm-plan <sha256>|--replacement-plan) [--json|--output text|json].")
        guard arguments.count >= 6, arguments[3] == "--project", let project = UUID(uuidString: arguments[4]) else { throw usage }
        let confirmation: String?
        switch arguments[5] {
        case "--dry-run", "--replacement-plan": confirmation = nil
        case "--confirm-plan":
            guard arguments.count >= 7, arguments[6].wholeMatch(of: /[0-9a-f]{64}/) != nil else { throw usage }
            confirmation = arguments[6]
        default: throw usage
        }
        let output: CLIOutputFormat
        switch Array(arguments.dropFirst(confirmation == nil ? 6 : 7)) {
        case [], ["--output", "text"]: output = .text
        case ["--json"], ["--output", "json"]: output = .json
        default: throw usage
        }
        return Self(identifier: try CLICommand.validatedNodeIdentifier(arguments[2]), projectUUID: project, output: output,
                    confirmation: confirmation, replacementPlan: arguments[5] == "--replacement-plan")
    }

    func run(environment: CLIEnvironment) throws -> CLIRunResult {
        guard let scope = environment.authorizedClusterDrainScope,
              scope.projectIdentifier == projectUUID.uuidString.lowercased(),
              let node = scope.resourceIdentifier.flatMap(UUID.init(uuidString:)) else {
            throw HostwrightDiagnostic(code: .daemonDenied, message: "Drain preview requires an authorized worker and project.")
        }
        if replacementPlan {
            guard let status = environment.clusterReplacementStatus else {
                throw HostwrightDiagnostic(code: .daemonUnavailable, message: "Replacement status requires the cluster control daemon.")
            }
            return try status(projectUUID, node, output)
        }
        if let confirmation {
            guard let confirm = environment.confirmClusterDrain, let caller = environment.clusterLifecycleCaller else {
                throw HostwrightDiagnostic(code: .daemonDenied, message: "Drain confirmation requires an authenticated operator.")
            }
            return try hostwrightWaitForAsync { try await confirm(projectUUID, node, confirmation, output, caller) }
        }
        guard let preview = environment.previewClusterDrain else {
            throw HostwrightDiagnostic(code: .daemonUnavailable, message: "Drain preview requires the cluster control daemon.")
        }
        return try hostwrightWaitForAsync { try await preview(projectUUID, node, output, environment.clusterLifecycleCaller) }
    }
}
