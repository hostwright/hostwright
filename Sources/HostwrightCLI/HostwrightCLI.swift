import Dispatch
import Foundation
import HostwrightCore
import HostwrightDaemonCore
import HostwrightHealth
import HostwrightImport
import HostwrightManifest
import HostwrightObservability
import HostwrightPolicy
import HostwrightReconciler
import HostwrightRegistry
import HostwrightRuntime
import HostwrightState
import HostwrightStorage

public enum HostwrightCLI {
    public static let starterManifest = """
    version: 3
    project: api-local

    services:
      api:
        image: ghcr.io/example/api:latest
        resources:
          requests:
            cpus: 1
            memory: 512MiB
          limits:
            cpus: 1
            memory: 512MiB
        ports:
          - "8080:8080"
        env:
          APP_ENV: development
        health:
          command: ["curl", "-f", "http://localhost:8080/health"]
          interval: 10s
        restart:
          policy: on-failure
      redis:
        image: redis:7
        resources:
          requests:
            cpus: 1
            memory: 256MiB
          limits:
            cpus: 1
            memory: 256MiB
        ports:
          - "6379:6379"

    """

    public static func run(arguments: [String], environment: CLIEnvironment = .live) -> CLIRunResult {
        let generatedCorrelationID = environment.observabilityCorrelationID()
        let correlationID = (try? HostwrightLogRecord(
            category: .cli,
            severity: .info,
            reason: .cliStarted,
            correlationID: generatedCorrelationID,
            outcome: .started
        )) == nil ? UUID().uuidString.lowercased() : generatedCorrelationID
        return HostwrightLogContext.withValues(
            sink: environment.observabilitySink,
            correlationID: correlationID
        ) {
            runTraced(arguments: arguments, environment: environment, correlationID: correlationID)
        }
    }

    public static func renderControlEventStream(
        stateDatabasePath: String,
        projectName: String?,
        filters: EventFilters,
        stream: EventStreamCLIOptions,
        output: CLIOutputFormat,
        page: HostwrightEventStreamPage
    ) -> CLIRunResult {
        EventsCommandRunner(
            stateStoreConfiguration: StateStoreConfiguration(
                explicitDatabasePath: stateDatabasePath
            ),
            projectName: projectName,
            filters: filters,
            stream: stream,
            output: output
        ).renderStream(
            page,
            pageSize: filters.limit ?? HostwrightEventStreamPage.defaultPageSize
        )
    }

    private static func runTraced(
        arguments: [String],
        environment: CLIEnvironment,
        correlationID: String
    ) -> CLIRunResult {
        let command = observabilityCommand(arguments)
        let alwaysSampledCommands = Set([
            "apply", "cleanup", "daemon", "down", "recovery", "restart", "rm", "run", "start",
            "stop", "up", "update"
        ]).contains(command)
        let traceAttributeCommands = Set([
            "apply", "cleanup", "daemon", "down", "recovery", "restart", "rm", "up", "update"
        ])
        guard let session = try? HostwrightTraceSession(
            traceID: correlationID,
            processCorrelationID: correlationID,
            selected: alwaysSampledCommands || HostwrightTraceSession.deterministicSelection(traceID: correlationID)
        ) else {
            return runObserved(arguments: arguments, environment: environment, correlationID: correlationID)
        }
        return HostwrightTraceContext.withSession(session) {
            var attributes = [try? HostwrightTraceAttribute(key: .component, value: "cli")]
                .compactMap { $0 }
            if traceAttributeCommands.contains(command) {
                if let commandAttribute = try? HostwrightTraceAttribute(key: .command, value: command) {
                    attributes.append(commandAttribute)
                }
            }
            let root = session.start(.cliRequest, attributes: attributes)
            return HostwrightTraceContext.withSpan(root) {
                let result = runObserved(
                    arguments: arguments,
                    environment: environment,
                    correlationID: correlationID
                )
                let status: HostwrightTraceSpanStatus = result.exitCode == 0
                    ? .succeeded
                    : (result.exitCode == 130 ? .cancelled : .failed)
                let sampling = status == .succeeded
                    ? (alwaysSampledCommands ? "all" : "deterministic-1-of-16")
                    : "failure-override"
                _ = session.finish(
                    root,
                    status: status,
                    attributes: session.rootCompletionAttributes(sampling: sampling)
                )
                session.complete(status: status)
                return result
            }
        }
    }

    private static func runObserved(
        arguments: [String],
        environment: CLIEnvironment,
        correlationID: String
    ) -> CLIRunResult {
        let command = observabilityCommand(arguments)
        emitCLIRecord(
            reason: .cliStarted,
            severity: .notice,
            outcome: .started,
            correlationID: correlationID,
            command: command,
            exitCode: nil
        )
        let startedAt = DispatchTime.now().uptimeNanoseconds
        let result = runUnobserved(arguments: arguments, environment: environment)
        let elapsed = (DispatchTime.now().uptimeNanoseconds - startedAt) / 1_000_000
        emitCLIRecord(
            reason: result.exitCode == 0 ? .cliSucceeded : .cliFailed,
            severity: result.exitCode == 0 ? .notice : .error,
            outcome: result.exitCode == 0 ? .succeeded : .failed,
            correlationID: correlationID,
            command: command,
            exitCode: result.exitCode,
            durationMilliseconds: elapsed
        )
        return result
    }

    private static func runUnobserved(arguments: [String], environment: CLIEnvironment) -> CLIRunResult {
        let outputHint = CLICommand.outputFormatHint(arguments: arguments) ?? .text
        do {
            let command = try CLICommand.parse(arguments: arguments)
            return try run(command: command, environment: environment)
        } catch let error as HostwrightDiagnostic {
            return failure(code: error.code, message: error.message, output: outputHint)
        } catch let error as HostwrightSupportBundleError {
            let diagnostic = error.diagnostic
            return failure(code: diagnostic.code, message: diagnostic.message, output: outputHint)
        } catch let error as CLIUsageError {
            return failure(code: .commandUsage, message: "\(error.message)\n\n\(helpText)", output: outputHint)
        } catch let error as ManifestParseError {
            return failure(issues: error.issues, output: outputHint)
        } catch {
            return failure(code: .fileIOFailed, message: String(describing: error), output: outputHint)
        }
    }

    private static func observabilityCommand(_ arguments: [String]) -> String {
        let supported = Set([
            "apply", "benchmark", "capabilities", "cleanup", "daemon", "diagnostics", "down",
            "doctor", "events", "export-stack", "extension", "help", "image", "init", "interactive",
            "lifecycle", "logs", "metrics", "network", "paths", "plan", "recovery", "registry", "scheduler",
            "observability", "plan-stack-update", "restart", "rm", "run", "runtime", "secret", "start", "state", "status",
            "stop", "storage", "traces", "up", "update", "validate", "version"
        ])
        guard let first = arguments.first else { return "help" }
        let normalized = first.hasPrefix("--") ? String(first.dropFirst(2)) : first
        return supported.contains(normalized) ? normalized : "unknown"
    }

    private static func emitCLIRecord(
        reason: HostwrightLogReason,
        severity: HostwrightLogSeverity,
        outcome: HostwrightLogOutcome,
        correlationID: String,
        command: String,
        exitCode: Int32?,
        durationMilliseconds: UInt64? = nil
    ) {
        var fields = [
            HostwrightLogField(name: .command, value: command, privacy: .publicValue)
        ]
        if let exitCode {
            fields.append(
                HostwrightLogField(
                    name: .exitCode,
                    value: String(exitCode),
                    privacy: .publicValue
                )
            )
        }
        if let durationMilliseconds {
            fields.append(
                HostwrightLogField(
                    name: .durationMilliseconds,
                    value: String(durationMilliseconds),
                    privacy: .publicValue
                )
            )
        }
        guard let record = try? HostwrightLogRecord(
            category: .cli,
            severity: severity,
            reason: reason,
            correlationID: correlationID,
            outcome: outcome,
            fields: fields
        ) else { return }
        HostwrightLogContext.emit(record)
    }

    public static func run(command: CLICommand, environment: CLIEnvironment = .live) throws -> CLIRunResult {
        switch command {
        case .version:
            return CLIRunResult(standardOutput: "\(HostwrightIdentity.version)\n")
        case .capabilities(let output):
            let report = HostwrightCapabilityCatalog.report
            return CLIRunResult(
                standardOutput: output == .json
                    ? CLIJSON.capabilities(report)
                    : renderCapabilities(report)
            )
        case .observabilityStatus(let output):
            let status = environment.observabilityStatus()
            if output == .json {
                return CLIRunResult(standardOutput: CLIJSON.codable(status))
            }
            return CLIRunResult(
                standardOutput: """
                Hostwright local observability
                Schema: v\(status.schemaVersion)
                Subsystem: \(status.subsystem)
                Enabled: \(status.enabled)
                Minimum severity: \(status.minimumSeverity)
                Categories: \(status.categories.joined(separator: ", "))
                Field limit: \(status.maximumFieldCount) fields, \(status.maximumFieldValueBytes) bytes each
                Payload limit: \(status.maximumPayloadBytes) bytes
                Active signpost limit: \(status.maximumActiveSignposts)
                Durable authority: \(status.durableAuthority)
                Rotation authority: \(status.rotationAuthority)
                Automatic upload: \(status.automaticUpload)

                """
            )
        case .runtimeProviders(let output):
            return try RuntimeProvidersCommandRunner(
                output: output,
                environment: environment
            ).run()
        case .runtimeMigrate(let options):
            return RuntimeProviderMigrationCommandRunner(
                options: options,
                environment: environment
            ).run()
        case .paths(let stateDatabasePath, let output):
            let resolution = try hostwrightLocalPathResolution(
                explicitPath: stateDatabasePath,
                environment: environment
            )
            let status = localPathStatus(resolution: resolution, environment: environment)
            let daemonLockPath = try resolution.daemonLockPath()
            if output == .json {
                return CLIRunResult(
                    standardOutput: CLIJSON.localPaths(
                        resolution,
                        readiness: status.readiness,
                        daemonLockPath: daemonLockPath,
                        targetExists: status.targetExists,
                        legacyExists: status.legacyExists,
                        migrationJournalExists: status.migrationJournalExists,
                        policyError: status.policyError
                    )
                )
            }
            return CLIRunResult(
                standardOutput: renderLocalPaths(
                    resolution,
                    readiness: status.readiness,
                    daemonLockPath: daemonLockPath,
                    migrationJournalExists: status.migrationJournalExists,
                    policyError: status.policyError
                )
            )
        case .state(let action, let stateDatabasePath, let output):
            return StateMaintenanceCommandRunner(
                stateStoreConfiguration: try hostwrightStateStoreConfiguration(
                    explicitPath: stateDatabasePath,
                    environment: environment
                ),
                action: action,
                output: output,
                environment: environment
            ).run()
        case .secret(let options):
            return try SecretCommandRunner(
                options: options,
                environment: environment
            ).run()
        case .registry(let options):
            return try RegistryCommandRunner(
                options: options,
                environment: environment
            ).run()
        case .image(let options):
            return try ImageCommandRunner(
                options: options,
                environment: environment
            ).run()
        case .volume(let options):
            return try StorageCommandRunner(
                options: options,
                environment: environment
            ).run()
        case .daemon(let options):
            return try DaemonLifecycleCommandRunner(
                options: options,
                controller: environment.daemonLifecycleController(),
                controlIdentityBootstrap: environment.controlIdentityBootstrap
            ).run()
        case .restartBudget(let options):
            return try RestartBudgetCommandRunner(
                options: options,
                stateStoreConfiguration: try hostwrightStateStoreConfiguration(
                    explicitPath: options.stateDatabasePath,
                    environment: environment
                )
            ).run()
        case .maintenance(let options):
            return try MaintenanceCommandRunner(
                options: options,
                stateStoreConfiguration: try hostwrightStateStoreConfiguration(
                    explicitPath: options.stateDatabasePath,
                    environment: environment
                ),
                environment: environment
            ).run()
        case .ownership(let options):
            return try OwnershipCommandRunner(
                options: options,
                stateStoreConfiguration: try hostwrightStateStoreConfiguration(
                    explicitPath: options.stateDatabasePath,
                    environment: environment
                )
            ).run()
        case .metrics(let options):
            return try MetricsCommandRunner(
                options: options,
                stateStoreConfiguration: try hostwrightStateStoreConfiguration(
                    explicitPath: options.stateDatabasePath,
                    environment: environment
                ),
                environment: environment
            ).run()
        case .traces(let options):
            return try TraceCommandRunner(
                options: options,
                stateStoreConfiguration: try hostwrightStateStoreConfiguration(
                    explicitPath: options.stateDatabasePath,
                    environment: environment
                ),
                environment: environment
            ).run()
        case .supportBundle(let options):
            return try SupportBundleCommandRunner(
                options: options,
                stateStoreConfiguration: try hostwrightStateStoreConfiguration(
                    explicitPath: options.stateDatabasePath,
                    environment: environment
                ),
                environment: environment
            ).run()
        case .migrateManifestPreview(let path, let output):
            let source = try hostwrightReadManifestText(path: path, environment: environment)
            let preview = try ManifestMigrator.previewV3(source)
            return CLIRunResult(
                standardOutput: output == .json
                    ? CLIJSON.manifestMigrationPreview(preview)
                    : preview.migratedManifest
            )
        case .help:
            return CLIRunResult(standardOutput: helpText)
        case .nodeAdd(let options):
            return try options.run(environment: environment)
        case .clusterInit(let output):
            return try ClusterInitCommand.run(output: output, environment: environment)
        case .clusterSecretPolicy(let options):
            return try options.run(environment: environment)
        case .nodeJoin(let rejoin, let output):
            return try ClusterWorkerJoinCommand.run(rejoin: rejoin, output: output, environment: environment)
        case .nodeRemove(let options):
            return try options.run(environment: environment)
        case .nodeReset(let options):
            return try options.run(environment: environment)
        case .nodeStatus(let action, let output):
            return try NodeStatusCommand.run(action, output: output, environment: environment)
        case .initManifest:
            return try initManifest(environment: environment)
        case .importStack(let path, let output, let teamProfilePath):
            return try importStack(path: path, output: output, teamProfilePath: teamProfilePath, environment: environment)
        case .exportStack(let path, let output):
            return try exportStack(path: path, output: output, environment: environment)
        case .planStackUpdate(let currentPath, let desiredPath, let output):
            return try planStackUpdate(
                currentPath: currentPath,
                desiredPath: desiredPath,
                output: output,
                environment: environment
            )
        case .validate(let path, let teamProfilePath):
            let validated = try loadValidManifest(path: path, teamProfilePath: teamProfilePath, environment: environment)
            let standardOutput = "Valid hostwright manifest: \(path)\nProject: \(validated.manifest.project ?? "<missing>")\nServices: \(validated.manifest.services.count)\n" + hostwrightTeamProfileText(validated)
            return CLIRunResult(standardOutput: standardOutput)
        case .plan(let path, let output, let teamProfilePath):
            let validated = try loadValidManifest(path: path, teamProfilePath: teamProfilePath, environment: environment)
            let plan = ReconciliationPlanner().plan(manifest: validated.manifest)
            let binding = validated.previewBinding(planHash: plan.planHash)
            let standardOutput = output == .json
                ? CLIJSON.plan(plan, teamBinding: binding)
                : PlanRenderer.render(plan) + hostwrightTeamProfileText(validated, planHash: plan.planHash)
            return CLIRunResult(standardOutput: standardOutput)
        case .status(let path, let stateDatabasePath, let output, let runtimeProvider):
            return StatusCommandRunner(
                manifestPath: path,
                stateStoreConfiguration: try hostwrightStateStoreConfiguration(
                    explicitPath: stateDatabasePath,
                    environment: environment
                ),
                output: output,
                runtimeProvider: runtimeProvider,
                environment: environment
            ).run()
        case .apply(
            let path,
            let stateDatabasePath,
            let confirmedPlanHash,
            let teamProfilePath,
            let approvalRecordPath,
            let runtimeProvider
        ):
            return ApplyLifecycleCompatibilityRunner(
                manifestPath: path,
                stateDatabasePath: stateDatabasePath,
                confirmedPlanHash: confirmedPlanHash,
                teamProfilePath: teamProfilePath,
                approvalRecordPath: approvalRecordPath,
                runtimeProvider: runtimeProvider,
                environment: environment
            ).run()
        case .lifecycle(let options):
            return LifecycleCommandRunner(
                options: options,
                driver: LifecycleLiveDriver(environment: environment, options: options)
            ).run()
        case .interactive(let options):
            return InteractiveCommandRunner(
                options: options,
                environment: environment
            ).run()
        case .logs(let serviceName, let path, let tail, let stateDatabasePath, let runtimeProvider):
            return LogsCommandRunner(
                serviceName: serviceName,
                manifestPath: path,
                tail: tail,
                stateStoreConfiguration: try hostwrightStateStoreConfiguration(
                    explicitPath: stateDatabasePath,
                    environment: environment
                ),
                runtimeProvider: runtimeProvider,
                environment: environment
            ).run()
        case .events(let stateDatabasePath, let projectName, let filters, let stream, let output):
            return try runEvents(
                stateDatabasePath: stateDatabasePath, projectName: projectName, filters: filters,
                stream: stream, output: output, environment: environment
            )
        case .recovery(let action, let stateDatabasePath, let projectName, let output):
            return RecoveryCommandRunner(
                stateStoreConfiguration: try hostwrightStateStoreConfiguration(
                    explicitPath: stateDatabasePath,
                    environment: environment
                ),
                action: action,
                projectName: projectName,
                output: output,
                environment: environment
            ).run()
        case .cleanup(let path, let stateDatabasePath, let confirmation, let teamProfilePath, let approvalRecordPath):
            return CleanupCommandRunner(
                manifestPath: path,
                stateStoreConfiguration: try hostwrightStateStoreConfiguration(
                    explicitPath: stateDatabasePath,
                    environment: environment
                ),
                confirmation: confirmation,
                teamProfilePath: teamProfilePath,
                approvalRecordPath: approvalRecordPath,
                environment: environment
            ).run()
        case .diagnostics(let stateDatabasePath, let bundlePath, let projectName, let manifestPath):
            return DiagnosticsCommandRunner(
                stateStoreConfiguration: try hostwrightStateStoreConfiguration(
                    explicitPath: stateDatabasePath,
                    environment: environment
                ),
                bundlePath: bundlePath,
                projectName: projectName,
                manifestPath: manifestPath,
                environment: environment
            ).run()
        case .benchmark(let options):
            return try BenchmarkCommandRunner(options: options, environment: environment).run()
        case .extensionCheck(let declarationPath, let executablePath, let output):
            return try checkExtension(
                declarationPath: declarationPath,
                executablePath: executablePath,
                output: output
            )
        case .plugin(let options):
            return diagnosticFailure(
                HostwrightDiagnostic(
                    code: .controlAPIUnavailable,
                    message: "Plugin lifecycle commands require the authenticated persistent Control API."
                ),
                output: options.output
            )
        case .doctor(let stateDatabasePath, let output):
            return doctor(
                stateDatabasePath: stateDatabasePath,
                environment: environment,
                output: output
            )
        case .scheduler(let options):
            return diagnosticFailure(
                HostwrightDiagnostic(
                    code: .controlAPIUnavailable,
                    message: "Scheduler commands require the authenticated persistent Control API; local scheduler execution is unavailable."
                ),
                output: options.output
            )
        }
    }

    private static func renderLocalPaths(
        _ resolution: HostwrightLocalPathResolution,
        readiness: HostwrightLocalPathReadiness,
        daemonLockPath: String,
        migrationJournalExists: Bool,
        policyError: String?
    ) -> String {
        let policyLine = policyError.map { "Path policy error: \($0)\n" } ?? ""
        return """
        Hostwright local paths
        State origin: \(resolution.statePathOrigin.rawValue)
        Readiness: \(readiness.rawValue)
        State DB: \(resolution.stateDatabasePath)
        Application Support: \(resolution.layout.applicationSupportDirectory)
        Configuration: \(resolution.layout.configurationDirectory)
        Runtime: \(resolution.layout.runtimeDirectory)
        Metadata: \(resolution.layout.metadataDirectory)
        Backups: \(resolution.layout.backupsDirectory)
        Caches: \(resolution.layout.cacheDirectory)
        Logs: \(resolution.layout.logDirectory)
        Control socket: \(resolution.layout.controlSocket)
        Daemon lock: \(daemonLockPath)
        Legacy state candidate: \(resolution.legacyStateDatabase)
        Migration journal: \(resolution.legacyStateMigrationJournal) (\(migrationJournalExists ? "present" : "absent"))
        \(policyLine)

        """
    }

    private static func localPathStatus(
        resolution: HostwrightLocalPathResolution,
        environment: CLIEnvironment
    ) -> (
        readiness: HostwrightLocalPathReadiness,
        targetExists: Bool,
        legacyExists: Bool,
        migrationJournalExists: Bool,
        policyError: String?
    ) {
        let targetExists = environment.fileExists(resolution.stateDatabasePath)
        let legacyExists = environment.fileExists(resolution.legacyStateDatabase)
        let migrationJournalExists = resolution.usesApplicationSupportState &&
            environment.fileExists(resolution.legacyStateMigrationJournal)
        if targetExists && legacyExists {
            return (.blockedConflict, true, true, migrationJournalExists, nil)
        }
        do {
            try StateStoreConfiguration(localPathResolution: resolution)
                .validateProspectivePath()
        } catch {
            return (
                .blockedPolicy,
                targetExists,
                legacyExists,
                migrationJournalExists,
                doctorDiagnostic(error)
            )
        }
        if migrationJournalExists {
            return (.migrationRequired, targetExists, legacyExists, true, nil)
        }
        if targetExists {
            return (.ready, true, false, false, nil)
        }
        if resolution.usesApplicationSupportState && legacyExists {
            return (.migrationRequired, false, true, false, nil)
        }
        return (.needsCreation, false, legacyExists, false, nil)
    }

    private static func initManifest(environment: CLIEnvironment) throws -> CLIRunResult {
        let path = HostwrightIdentity.manifestFileName
        if environment.fileExists(path) {
            return failure(code: .fileAlreadyExists, message: "\(path) already exists. init will not overwrite it.")
        }

        try hostwrightWriteLocalText(path: path, text: starterManifest, role: "starter manifest", environment: environment)
        return CLIRunResult(standardOutput: "Created \(path)\n")
    }

    private static func importStack(
        path: String,
        output: CLIOutputFormat,
        teamProfilePath: String?,
        environment: CLIEnvironment
    ) throws -> CLIRunResult {
        let text = try hostwrightReadLocalText(path: path, role: "stack file", environment: environment)

        if output == .json {
            let result = HostwrightCompose.importDocument(text)
            let exitCode: CLIExitCode = result.succeeded ? .success : .validation
            let validatedManifest: TeamValidatedManifest?
            if result.succeeded, let manifestText = result.manifestText {
                validatedManifest = try hostwrightValidatedManifest(
                    text: manifestText,
                    teamProfilePath: teamProfilePath,
                    environment: environment
                )
            } else {
                validatedManifest = nil
            }
            let envelope = CLIJSON.composeImport(
                path: path,
                result: result,
                validatedManifest: validatedManifest
            )
            return result.succeeded
                ? CLIRunResult(standardOutput: envelope, exitCode: exitCode.rawValue)
                : CLIRunResult(standardError: envelope, exitCode: exitCode.rawValue)
        }

        let result = StackFileImporter.convert(text)
        let exitCode: CLIExitCode = result.succeeded ? .success : .validation
        var validatedManifest: TeamValidatedManifest?
        if let manifestText = result.manifestText, result.succeeded {
            validatedManifest = try hostwrightValidatedManifest(
                text: manifestText,
                teamProfilePath: teamProfilePath,
                environment: environment
            )
        }

        if result.succeeded, let manifestText = result.manifestText {
            let warningText = result.warnings.isEmpty ? "" : result.warnings.map(\.rendered).joined(separator: "\n") + "\n"
            let teamText = validatedManifest.map { hostwrightTeamProfileText($0) } ?? ""
            return CLIRunResult(standardOutput: manifestText, standardError: warningText + teamText, exitCode: exitCode.rawValue)
        }

        return CLIRunResult(
            standardError: result.errors.map(\.rendered).joined(separator: "\n") + "\n",
            exitCode: exitCode.rawValue
        )
    }

    private static func exportStack(
        path: String,
        output: CLIOutputFormat,
        environment: CLIEnvironment
    ) throws -> CLIRunResult {
        let manifest: HostwrightManifest
        do {
            let text = try hostwrightReadBoundedManifestText(
                path: path,
                maximumBytes: ManifestParser.maximumUTF8Bytes,
                environment: environment
            )
            manifest = try ManifestParser.parse(text)
        } catch let error as ManifestParseError where output == .json {
            let result = ComposeExportResult(
                succeeded: false,
                composeText: nil,
                lossReport: composeManifestLossReport(
                    operation: .exporting,
                    issues: error.issues
                )
            )
            return CLIRunResult(
                standardError: CLIJSON.composeExport(path: path, result: result),
                exitCode: CLIExitCode.validation.rawValue
            )
        }
        let result = HostwrightCompose.exportDocument(manifest)
        let exitCode: CLIExitCode = result.succeeded ? .success : .validation
        if output == .json {
            let envelope = CLIJSON.composeExport(path: path, result: result)
            return result.succeeded
                ? CLIRunResult(standardOutput: envelope, exitCode: exitCode.rawValue)
                : CLIRunResult(standardError: envelope, exitCode: exitCode.rawValue)
        }
        guard result.succeeded, let composeText = result.composeText else {
            return CLIRunResult(
                standardError: renderComposeLosses(result.lossReport),
                exitCode: exitCode.rawValue
            )
        }
        return CLIRunResult(
            standardOutput: composeText,
            standardError: renderComposeLosses(result.lossReport),
            exitCode: exitCode.rawValue
        )
    }

    private static func planStackUpdate(
        currentPath: String,
        desiredPath: String,
        output: CLIOutputFormat,
        environment: CLIEnvironment
    ) throws -> CLIRunResult {
        var snapshots: [String: String] = [:]
        func snapshot(_ path: String) throws -> String {
            let identity = canonicalComposeInputIdentity(path)
            if let text = snapshots[identity] { return text }
            let text = try hostwrightReadBoundedManifestText(
                path: path,
                maximumBytes: ManifestParser.maximumUTF8Bytes,
                environment: environment
            )
            guard text.utf8.count <= ManifestParser.maximumUTF8Bytes else {
                throw ManifestParseError.failed([
                    ManifestIssue(
                        code: .manifestUnsupportedFeature,
                        message: "Manifest exceeds the 1 MiB UTF-8 limit.",
                        path: "$"
                    )
                ])
            }
            snapshots[identity] = text
            return text
        }
        let current: HostwrightManifest
        do {
            current = try ManifestParser.parse(snapshot(currentPath))
        } catch let error as ManifestParseError where output == .json {
            return composeUpdateParseFailure(
                currentPath: currentPath,
                desiredPath: desiredPath,
                issues: error.issues,
                prefix: "current"
            )
        }
        let desired: HostwrightManifest
        do {
            desired = try ManifestParser.parse(snapshot(desiredPath))
        } catch let error as ManifestParseError where output == .json {
            return composeUpdateParseFailure(
                currentPath: currentPath,
                desiredPath: desiredPath,
                issues: error.issues,
                prefix: "desired"
            )
        }
        let plan = HostwrightCompose.planUpdate(current: current, desired: desired)
        let exitCode: CLIExitCode = plan.accepted ? .success : .validation
        if output == .json {
            let envelope = CLIJSON.composeUpdatePlan(
                currentPath: currentPath,
                desiredPath: desiredPath,
                plan: plan
            )
            return plan.accepted
                ? CLIRunResult(standardOutput: envelope, exitCode: exitCode.rawValue)
                : CLIRunResult(standardError: envelope, exitCode: exitCode.rawValue)
        }
        guard plan.accepted else {
            return CLIRunResult(
                standardError: renderComposeLosses(plan.lossReport),
                exitCode: exitCode.rawValue
            )
        }
        let changes = plan.changes.isEmpty
            ? ["- none"]
            : plan.changes.map {
                "- \($0.kind.rawValue) \($0.serviceName): \($0.fields.joined(separator: ", "))"
            }
        let rendered = ([
            "Compose update plan",
            "Accepted: true",
            "Mutates runtime: false",
            "Changes:",
        ] + changes).joined(separator: "\n") + "\n"
        return CLIRunResult(
            standardOutput: rendered,
            standardError: renderComposeLosses(plan.lossReport),
            exitCode: exitCode.rawValue
        )
    }

    private static func canonicalComposeInputIdentity(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }

    private static func composeUpdateParseFailure(
        currentPath: String,
        desiredPath: String,
        issues: [ManifestIssue],
        prefix: String
    ) -> CLIRunResult {
        let plan = ComposeUpdatePlan(
            accepted: false,
            changes: [],
            lossReport: composeManifestLossReport(
                operation: .updatePlanning,
                issues: issues,
                prefix: prefix
            )
        )
        return CLIRunResult(
            standardError: CLIJSON.composeUpdatePlan(
                currentPath: currentPath,
                desiredPath: desiredPath,
                plan: plan
            ),
            exitCode: CLIExitCode.validation.rawValue
        )
    }

    private static func composeManifestLossReport(
        operation: ComposeOperation,
        issues: [ManifestIssue],
        prefix: String? = nil
    ) -> ComposeLossReport {
        ComposeLossReport(
            operation: operation,
            losses: issues.map { issue in
                let path: String
                if let prefix {
                    if let issuePath = issue.path {
                        path = issuePath == "$"
                            ? "$.\(prefix)"
                            : "$.\(prefix)" + String(issuePath.dropFirst())
                    } else {
                        path = "$.\(prefix)"
                    }
                } else {
                    path = issue.path ?? "$.document"
                }
                return ComposeLoss(
                    code: .invalidManifest,
                    severity: .error,
                    path: path,
                    message: RuntimeRedactionPolicy.default.redact(issue.message),
                    line: issue.line
                )
            }
        )
    }

    private static func renderComposeLosses(_ report: ComposeLossReport) -> String {
        guard !report.losses.isEmpty else { return "" }
        return report.losses.map { loss in
            let line = loss.line.map { " line \($0)" } ?? ""
            let policy = loss.policyReasonCode.map { " [\($0)]" } ?? ""
            return "\(loss.code.rawValue) \(loss.path)\(line): \(loss.message)\(policy)"
        }.joined(separator: "\n") + "\n"
    }

    private static func doctor(
        stateDatabasePath: String?,
        environment: CLIEnvironment,
        output: CLIOutputFormat
    ) -> CLIRunResult {
        let pathResolution: HostwrightLocalPathResolution?
        let pathResolutionError: String?
        do {
            pathResolution = try environment.localPathResolution(stateDatabasePath)
            pathResolutionError = nil
        } catch {
            pathResolution = nil
            pathResolutionError = doctorDiagnostic(error)
        }
        let pathStatus = pathResolution.map {
            localPathStatus(resolution: $0, environment: environment)
        }
        let containerExecutablePath = environment.executablePath("container")
        let runtimeSnapshot = doctorRuntimeSnapshot(
            containerExecutablePath: containerExecutablePath,
            environment: environment
        )
        let state = doctorStateSnapshot(
            resolution: pathResolution,
            pathStatus: pathStatus
        )
        let inputs = DoctorInputs(
            operatingSystemDescription: environment.operatingSystemDescription(),
            platform: environment.platformSnapshot(),
            containerExecutablePath: containerExecutablePath,
            manifestExists: environment.fileExists(HostwrightIdentity.manifestFileName),
            runtimeSnapshot: runtimeSnapshot,
            stateSnapshot: state.snapshot,
            systemSnapshot: environment.doctorSystemSnapshot(),
            resourceSnapshot: environment.resourceSnapshot(),
            localPathResolution: pathResolution,
            localPathReadiness: pathStatus?.readiness,
            localPathPolicyError: pathStatus?.policyError ?? pathResolutionError,
            workerSleepStatus: state.isWorker ? DoctorSystemProbe.workerSleepStatus() : nil
        )
        let report = HostwrightDoctor.report(inputs: inputs)
        let exitCode = doctorExitCode(report)
        if output == .json {
            return CLIRunResult(
                standardOutput: CLIJSON.doctor(report),
                exitCode: exitCode.rawValue
            )
        }
        let lines = report.checks.flatMap { check -> [String] in
            let message = RuntimeRedactionPolicy.default.redact(check.message)
            var rendered = [
                "[\(check.status.rawValue)] \(check.identifier.rawValue): \(message)"
            ]
            if let remediation = check.remediation {
                rendered.append(
                    "  Remediation: \(RuntimeRedactionPolicy.default.redact(remediation))"
                )
            }
            return rendered
        }
        return CLIRunResult(
            standardOutput: "Hostwright doctor\nReadiness: \(report.readiness.rawValue)\n"
                + lines.joined(separator: "\n")
                + "\n",
            exitCode: exitCode.rawValue
        )
    }

    private static func doctorRuntimeSnapshot(
        containerExecutablePath: String?,
        environment: CLIEnvironment
    ) -> DoctorRuntimeSnapshot {
        guard containerExecutablePath != nil else {
            return DoctorRuntimeSnapshot(
                availability: .cliMissing,
                diagnostic: "Apple container CLI was not found."
            )
        }
        do {
            let adapter = environment.runtimeAdapter()
            let report = try hostwrightWaitForAsync {
                try await adapter.runtimeReadiness()
            }
            let availability: DoctorRuntimeAvailability
            switch report.serviceState {
            case .running:
                availability = .ready
            case .notRunning:
                availability = .serviceNotRunning
            case .unregistered:
                availability = .serviceUnregistered
            }
            return DoctorRuntimeSnapshot(
                availability: availability,
                cliVersion: report.cliVersion,
                serviceVersion: report.serviceVersion,
                serviceBuild: report.serviceBuild
            )
        } catch let error as RuntimeAdapterError {
            let availability: DoctorRuntimeAvailability
            if case .permissionDenied = error {
                availability = .permissionDenied
            } else {
                availability = .probeFailed
            }
            return DoctorRuntimeSnapshot(
                availability: availability,
                diagnostic: doctorDiagnostic(error.redacted())
            )
        } catch {
            return DoctorRuntimeSnapshot(
                availability: .probeFailed,
                diagnostic: doctorDiagnostic(error)
            )
        }
    }

    private static func doctorExitCode(_ report: DoctorReport) -> CLIExitCode {
        if report.checks.contains(where: { $0.status == .unsupported }) {
            return .validation
        }
        if report.checks.contains(where: {
            ($0.identifier == .statePathPolicy || $0.identifier == .statePermissions)
                && $0.status == .blocked
        }) {
            return .validation
        }
        if report.checks.contains(where: {
            $0.identifier == .stateIntegrity && $0.status == .blocked
        }) {
            return .stateUnavailable
        }
        if report.hasFailures {
            return .validation
        }
        if report.hasExternalConstraints {
            return .runtimeUnavailable
        }
        return .success
    }

    private static func loadValidManifest(
        path: String,
        teamProfilePath: String?,
        environment: CLIEnvironment
    ) throws -> TeamValidatedManifest {
        let text = try hostwrightReadManifestText(path: path, environment: environment)
        return try hostwrightValidatedManifest(text: text, teamProfilePath: teamProfilePath, environment: environment)
    }

    private static func failure(issues: [ManifestIssue], output: CLIOutputFormat = .text) -> CLIRunResult {
        let exitCode = CLIExitCode.validation
        if output == .json {
            return CLIRunResult(standardError: CLIJSON.manifestError(issues: issues, exitCode: exitCode), exitCode: exitCode.rawValue)
        }
        return CLIRunResult(standardError: render(issues: issues), exitCode: exitCode.rawValue)
    }

    private static func render(issues: [ManifestIssue]) -> String {
        issues.map(\.rendered).joined(separator: "\n") + "\n"
    }

    static func failure(code: HostwrightErrorCode, message: String, output: CLIOutputFormat = .text) -> CLIRunResult {
        let exitCode = CLIExitCode.mapped(from: code)
        let redactedMessage = RuntimeRedactionPolicy.default.redact(message)
        if output == .json {
            return CLIRunResult(standardError: CLIJSON.error(code: code, message: redactedMessage, exitCode: exitCode), exitCode: exitCode.rawValue)
        }
        return CLIRunResult(standardError: "\(code.rawValue): \(redactedMessage)\n", exitCode: exitCode.rawValue)
    }
}
