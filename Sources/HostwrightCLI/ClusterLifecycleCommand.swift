import HostwrightCore
import HostwrightManifest

func runLifecycleCommand(_ options: LifecycleCLIOptions, environment: CLIEnvironment) throws -> CLIRunResult {
    guard options.cluster else {
        return LifecycleCommandRunner(
            options: options, driver: LifecycleLiveDriver(environment: environment, options: options)
        ).run()
    }
    guard let run = environment.runClusterLifecycle, let subject = environment.clusterLifecycleSubjectID else {
        throw HostwrightDiagnostic(code: .daemonUnavailable, message: "Cluster \(options.command.rawValue) requires the initialized control daemon.")
    }
    let manifest = try hostwrightReadBoundedManifestText(
        path: options.manifestPath, maximumBytes: ManifestParser.maximumUTF8Bytes, environment: environment
    )
    return try hostwrightWaitForAsync { try await run(options, manifest, subject, environment.clusterLifecycleCaller) }
}
