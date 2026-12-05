import Foundation
import HostwrightCore
import HostwrightDaemonCore

struct DaemonLifecycleCommandRunner {
    static let helpText = """
          hostwright daemon status [--json|--output text|json]
          hostwright daemon audit-export
          hostwright daemon install --daemon-executable <absolute-hostwrightd> --config <absolute-hostwright.yaml> [--json|--output text|json]
          hostwright daemon validate|bootstrap|bootstrap-identities|start|stop|kickstart|rollback|disable|repair|uninstall [--json|--output text|json]
          hostwright daemon upgrade --daemon-executable <absolute-hostwrightd> --config <absolute-hostwright.yaml> [--json|--output text|json]
        """

    let options: DaemonCLIOptions
    let controller: DaemonLifecycleController
    var controlIdentityBootstrap: (Bool) throws -> Void = { _ in }
    var controlIdentityPathValidation: () throws -> Void = {
        try HostwrightControlIdentityBootstrap.validateManagedPaths()
    }

    func run() throws -> CLIRunResult {
        do {
            let result: DaemonLifecycleResult
            switch options.action {
            case .auditExport:
                throw HostwrightDiagnostic(
                    code: .controlAPIUnavailable,
                    message: "Audit export requires the authenticated local Control API."
                )
            case .bootstrapIdentities:
                try controlIdentityBootstrap(false)
                return CLIRunResult(standardOutput: options.output == .json
                    ? CLIJSON.codable(IdentityBootstrapResult())
                    : "Control identities are ready for the selected local state.\n")
            case .status:
                let status = try controller.status()
                result = DaemonLifecycleResult(
                    operation: .status,
                    changed: false,
                    reasonCode: status.reasonCode,
                    status: status
                )
            case .lifecycle(let operation):
                let refreshIdentity = [.install, .upgrade, .repair].contains(operation)
                if refreshIdentity { try controlIdentityPathValidation() }
                result = try controller.perform(
                    operation,
                    daemonExecutablePath: options.daemonExecutablePath,
                    configPath: options.configPath,
                    verifiedTransition: refreshIdentity ? { _ in
                        try controlIdentityBootstrap(true)
                    } : nil
                )
            }
            if options.output == .json {
                return CLIRunResult(standardOutput: CLIJSON.codable(result))
            }
            return CLIRunResult(standardOutput: render(result))
        } catch let error as DaemonLifecycleError {
            throw HostwrightDiagnostic(
                code: diagnosticCode(for: error),
                message: error.description
            )
        }
    }

    private func diagnosticCode(
        for error: DaemonLifecycleError
    ) -> HostwrightErrorCode {
        switch error {
        case .invalidRequest, .notInstalled, .rollbackUnavailable:
            return .daemonInvalid
        case .unsafePath, .externalServiceConflict, .unmanagedDaemonProcess:
            return .daemonDenied
        case .processInventoryUnavailable, .commandFailed:
            return .daemonUnavailable
        case .conflict:
            return .daemonConflict
        case .recoveryRequired, .verificationFailed:
            return .daemonPartialEffect
        case .cancelled:
            return .daemonCancelled
        }
    }

    private func render(_ result: DaemonLifecycleResult) -> String {
        let status = result.status
        return """
        Hostwright daemon lifecycle v\(result.schemaVersion)
        Operation: \(displayOperation)
        Changed: \(result.changed ? "true" : "false")
        Reason: \(result.reasonCode.rawValue)
        Readiness: \(status.readiness.rawValue)
        Label: \(status.label)
        Domain: \(status.domain)
        Property list: \(status.propertyListPath)
        Executable: \(status.daemonExecutablePath ?? "none")
        Configuration: \(status.configPath ?? "none")
        Generation: \(status.generation.map(String.init) ?? "none")
        Installation ID: \(status.installationID ?? "none")
        Process: \(status.processID.map(String.init) ?? "none")
        Pending operation: \(status.pendingOperation?.rawValue ?? "none")

        """
    }

    private var displayOperation: String {
        switch options.action {
        case .auditExport: "audit-export"
        case .bootstrapIdentities: "bootstrap-identities"
        case .status: "status"
        case .lifecycle(let operation): operation.rawValue
        }
    }
}

private struct IdentityBootstrapResult: Encodable {
    let schemaVersion = 1
    let operation = "daemon.bootstrap-identities"
    let status = "succeeded"
}

extension CLICommand {
    static func daemonCommand(arguments: [String]) throws -> CLICommand {
        guard arguments.count >= 2 else {
            throw CLIUsageError(
                "daemon requires audit-export, bootstrap-identities, status, install, validate, bootstrap, start, stop, kickstart, upgrade, rollback, disable, repair, or uninstall."
            )
        }
        let action: DaemonCLIAction
        if arguments[1] == "bootstrap-identities" {
            action = .bootstrapIdentities
        } else if arguments[1] == "audit-export" {
            action = .auditExport
        } else if arguments[1] == "status" {
            action = .status
        } else if let operation = DaemonLifecycleOperation(rawValue: arguments[1]) {
            action = .lifecycle(operation)
        } else {
            throw CLIUsageError("daemon does not support operation '\(arguments[1])'.")
        }

        var daemonExecutablePath: String?
        var configPath: String?
        var output: CLIOutputFormat = action == .auditExport ? .json : .text
        var outputSelected = false
        var index = 2
        while index < arguments.count {
            switch arguments[index] {
            case "--daemon-executable":
                guard daemonExecutablePath == nil, index + 1 < arguments.count else {
                    throw CLIUsageError(
                        "daemon \(arguments[1]) accepts one value after --daemon-executable."
                    )
                }
                daemonExecutablePath = arguments[index + 1]
                index += 2
            case "--config":
                guard configPath == nil, index + 1 < arguments.count else {
                    throw CLIUsageError(
                        "daemon \(arguments[1]) accepts one value after --config."
                    )
                }
                configPath = arguments[index + 1]
                index += 2
            case "--json":
                guard !outputSelected else {
                    throw CLIUsageError("daemon \(arguments[1]) accepts one output selector.")
                }
                output = .json
                outputSelected = true
                index += 1
            case "--output":
                guard !outputSelected else {
                    throw CLIUsageError("daemon \(arguments[1]) accepts one output selector.")
                }
                output = try parseOutputValue(
                    arguments: arguments,
                    index: index,
                    commandName: "daemon \(arguments[1])"
                )
                outputSelected = true
                index += 2
            default:
                throw CLIUsageError(
                    "daemon \(arguments[1]) does not support argument '\(arguments[index])'."
                )
            }
        }

        if action == .auditExport && output != .json {
            throw CLIUsageError("daemon audit-export writes verified JSON.")
        }
        let acceptsInputs: Bool
        switch action {
        case .lifecycle(.install), .lifecycle(.upgrade):
            acceptsInputs = true
        default:
            acceptsInputs = false
        }
        if acceptsInputs {
            guard let daemonExecutablePath,
                  daemonExecutablePath.hasPrefix("/"),
                  let configPath,
                  configPath.hasPrefix("/") else {
                throw CLIUsageError(
                    "daemon \(arguments[1]) requires --daemon-executable <absolute-path> and --config <absolute-path>."
                )
            }
        } else if daemonExecutablePath != nil || configPath != nil {
            throw CLIUsageError(
                "daemon \(arguments[1]) does not accept --daemon-executable or --config."
            )
        }
        return .daemon(
            options: DaemonCLIOptions(
                action: action,
                daemonExecutablePath: daemonExecutablePath,
                configPath: configPath,
                output: output
            )
        )
    }
}
