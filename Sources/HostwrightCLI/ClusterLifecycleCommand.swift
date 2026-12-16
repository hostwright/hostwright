import HostwrightCluster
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
        path: options.manifestPath, maximumBytes: ManifestParser.maximumUTF8Bytes, environment: environment,
        expectedSHA256: options.manifestSHA256
    )
    do {
        return try hostwrightWaitForAsync { try await run(options, manifest, subject, environment.clusterLifecycleCaller) }
    } catch ClusterQUICLinkError.timedOut, ClusterQUICLinkError.closed {
        if options.dryRun {
            throw HostwrightDiagnostic(
                code: .daemonUnavailable,
                message: "The worker connection closed or timed out during planning. Check node status and preview again.")
        }
        throw HostwrightDiagnostic(
            code: .daemonPartialEffect,
            message: "The worker connection closed or timed out. The operation may have taken effect. Check status --cluster before retrying.")
    }
}

func hostwrightReadBoundedManifestText(
    path: String,
    maximumBytes: Int,
    environment: CLIEnvironment,
    expectedSHA256: String? = nil
) throws -> String {
    do {
        if let expectedSHA256 {
            return try environment.approvedManifest(path: path, maximumBytes: maximumBytes, sha256: expectedSHA256)
        }
        return try environment.readBoundedTextFile(path, maximumBytes)
    } catch let error as HostwrightDiagnostic where expectedSHA256 != nil {
        throw error
    } catch let error as ManifestParseError {
        throw error
    } catch {
        throw ManifestParseError.failed([
            ManifestIssue(
                code: .manifestFileIOFailed,
                message: "Manifest file could not be read safely.",
                path: "$"
            ),
        ])
    }
}
