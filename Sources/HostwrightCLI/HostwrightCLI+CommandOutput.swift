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
