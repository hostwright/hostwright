import Foundation
import HostwrightCLI
import HostwrightCommandTransport
import HostwrightCore

func daemonClusterControlManifestPath(_ path: String, caller: ClusterLifecycleCaller?) throws -> String {
    let absolute: String
    if path.hasPrefix("/") {
        absolute = URL(fileURLWithPath: path).standardizedFileURL.path
    } else if let caller, let directory = try CLIControlRoute.validate(request: caller.request)?.workingDirectory {
        absolute = URL(fileURLWithPath: directory, isDirectory: true).appendingPathComponent(path).standardizedFileURL.path
    } else {
        absolute = path
    }
    return try HostwrightLocalPathResolver.normalizedAbsolutePath(absolute, role: "control manifest")
}

func daemonClusterControlManifestMatches(_ saved: String?, options: LifecycleCLIOptions, caller: ClusterLifecycleCaller?) throws -> Bool {
    guard let saved else { return true }
    return try daemonClusterControlManifestPath(options.manifestPath, caller: caller) == saved
}
