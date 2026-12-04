import Foundation
import HostwrightExtensions

extension HostwrightCLI {
    static func checkExtension(
        declarationPath: String,
        executablePath: String,
        output: CLIOutputFormat
    ) throws -> CLIRunResult {
        let result = try ReviewedLocalExtensionHost().check(
            declarationURL: URL(fileURLWithPath: declarationPath),
            executableURL: URL(fileURLWithPath: executablePath)
        )
        if output == .json {
            return CLIRunResult(standardOutput: CLIJSON.extensionHandshake(result))
        }
        return CLIRunResult(
            standardOutput: """
            Reviewed-local extension handshake ready
            Identifier: \(result.identifier)
            Capability: \(result.capability.rawValue)
            Protocol version: \(result.protocolVersion)
            Declaration SHA-256: \(result.declarationSHA256)
            Executable SHA-256: \(result.executableSHA256)
            Duration: \(result.durationMilliseconds) ms
            Staging cleanup: succeeded

            """
        )
    }
}
