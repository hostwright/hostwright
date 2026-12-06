import Foundation
import HostwrightCore

extension HostwrightCLI {
    static func renderCapabilities(_ report: HostwrightCapabilityReport) -> String {
        let header = "Hostwright \(report.productVersion) (target \(report.releaseTarget))\n"
        let revision = report.contracts.controlAPIRevision ?? String(report.contracts.controlAPI)
        let cluster = report.contracts.clusterProtocol.map { ", cluster protocol v\($0)" } ?? ""
        let contracts = "Contracts: manifest v\(report.contracts.manifest), control API v\(revision)\(cluster), runtime provider API v\(report.contracts.runtimeProviderAPI), storage provider API v\(report.contracts.storageProviderAPI), network provider SPI v\(report.contracts.networkProviderSPI), plugin ABI v\(report.contracts.pluginABI), state schema v\(report.contracts.stateSchema)\n"
        let rows = report.capabilities.map {
            "\($0.identifier)\t\($0.state.rawValue)\tphase \(String(format: "%02d", $0.phase))\t#\($0.issue)\t\($0.title)"
        }.joined(separator: "\n")
        return header + contracts + rows + "\n"
    }
}

extension CLICommand {
    public static func outputFormatHint(arguments: [String]) -> CLIOutputFormat? {
        if arguments.first == "node", ["label", "taint", "cordon", "uncordon"].contains(arguments.dropFirst().first ?? "") {
            if let options = try? ClusterNodeMetadataOptions.parse(arguments) { return options.output }
            return arguments.last == "--json" ? .json : nil
        }
        if arguments.contains("--json") {
            return .json
        }
        guard let outputIndex = arguments.firstIndex(of: "--output"),
              arguments.indices.contains(arguments.index(after: outputIndex))
        else {
            return nil
        }
        return CLIOutputFormat(rawValue: arguments[arguments.index(after: outputIndex)])
    }
}

extension HostwrightCLI {
    public static func usageFailure(
        _ error: CLIUsageError,
        output: CLIOutputFormat = .text
    ) -> CLIRunResult {
        failure(
            code: .commandUsage,
            message: "\(error.message)\n\n\(helpText)",
            output: output
        )
    }

    public static func diagnosticFailure(
        _ diagnostic: HostwrightDiagnostic,
        output: CLIOutputFormat = .text
    ) -> CLIRunResult {
        failure(code: diagnostic.code, message: diagnostic.message, output: output)
    }
}
