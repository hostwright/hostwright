import Foundation
import HostwrightCore

public struct ClusterNodeDrainPreviewOptions: Equatable, Sendable {
    package let identifier: String
    package let projectUUID: UUID
    package let output: CLIOutputFormat

    static func parse(_ arguments: [String]) throws -> Self {
        let usage = CLIUsageError("Use node drain <name|uuid> --project <uuid> --dry-run [--json|--output text|json].")
        guard arguments.count >= 6, arguments[3] == "--project", let project = UUID(uuidString: arguments[4]),
              arguments[5] == "--dry-run" else { throw usage }
        let output: CLIOutputFormat
        switch Array(arguments.dropFirst(6)) {
        case [], ["--output", "text"]: output = .text
        case ["--json"], ["--output", "json"]: output = .json
        default: throw usage
        }
        return Self(identifier: try CLICommand.validatedNodeIdentifier(arguments[2]), projectUUID: project, output: output)
    }

    func run(environment: CLIEnvironment) throws -> CLIRunResult {
        guard let preview = environment.previewClusterDrain,
              let scope = environment.authorizedClusterDrainScope,
              scope.projectIdentifier == projectUUID.uuidString.lowercased(),
              let node = scope.resourceIdentifier.flatMap(UUID.init(uuidString:)) else {
            throw HostwrightDiagnostic(code: .daemonDenied, message: "Drain preview requires an authorized worker and project.")
        }
        return try hostwrightWaitForAsync { try await preview(projectUUID, node, output) }
    }
}
