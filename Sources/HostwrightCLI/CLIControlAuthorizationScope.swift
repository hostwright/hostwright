import Foundation
import HostwrightCore
import HostwrightManifest
import HostwrightState

public struct CLIControlAuthorizationScope: Equatable, Sendable {
    public let projectIdentifier: String?
    public let resourceIdentifier: String?

    public init(projectIdentifier: String?, resourceIdentifier: String?) {
        self.projectIdentifier = projectIdentifier
        self.resourceIdentifier = resourceIdentifier
    }
}

public enum CLIControlAuthorizationScopeResolver {
    public static func withExecutionAuthorizationFence<T>(
        command: CLICommand,
        arguments: [String],
        authorizedScope: CLIControlAuthorizationScope,
        environment: CLIEnvironment,
        mutating: Bool,
        _ body: () throws -> T
    ) throws -> T {
        func execute() throws -> T {
            guard try resolve(
                command: command,
                arguments: arguments,
                environment: environment
            ) == authorizedScope else {
                throw HostwrightDiagnostic(
                    code: .controlAPIInvalid,
                    message: "The daemon-authoritative CLI target changed before execution."
                )
            }
            let result = try body()
            if !mutating {
                guard try resolve(
                    command: command,
                    arguments: arguments,
                    environment: environment
                ) == authorizedScope else {
                    throw HostwrightDiagnostic(
                        code: .controlAPIInvalid,
                        message: "The daemon-authoritative CLI target changed during execution."
                    )
                }
            }
            return result
        }

        guard mutating else { return try execute() }
        guard let stateDatabasePath = try stateDatabasePath(
            for: command,
            environment: environment
        ) else {
            return try execute()
        }
        let store = SQLiteStateStore(
            configuration: StateStoreConfiguration(explicitDatabasePath: stateDatabasePath)
        )
        return try StateUpgradeService(store: store).withSerializedLifecycleMutation(
            lockWaitMilliseconds: 30_000,
            execute
        )
    }

    public static func validate(
        declared: CLIControlAuthorizationScope,
        command: CLICommand,
        arguments: [String],
        environment: CLIEnvironment
    ) throws {
        let authoritative = try resolve(
            command: command,
            arguments: arguments,
            environment: environment
        )
        guard authoritative == declared else {
            throw HostwrightDiagnostic(
                code: .controlAPIInvalid,
                message: "The declared CLI authorization scope does not match the authoritative command target."
            )
        }
    }

    public static func resolve(
        command: CLICommand,
        arguments: [String],
        environment: CLIEnvironment
    ) throws -> CLIControlAuthorizationScope {
        if case .image(let options) = command, let identifier = options.clusterNodeIdentifier {
            let worker = try environment.clusterWorkerRemovals?.workerUUID(nameOrUUID: identifier)
            return CLIControlAuthorizationScope(projectIdentifier: nil, resourceIdentifier: worker?.uuidString.lowercased())
        }
        if case .nodeRemove(let options) = command {
            let worker = try environment.clusterWorkerRemovals?.workerUUID(nameOrUUID: options.identifier)
            return CLIControlAuthorizationScope(projectIdentifier: nil, resourceIdentifier: worker?.uuidString.lowercased())
        }
        if case .clusterReplicaLogs(let options) = command {
            guard let resolve = environment.clusterReplicaLogScope else {
                return CLIControlAuthorizationScope(projectIdentifier: nil, resourceIdentifier: nil)
            }
            return try resolve(options)
        }
        if case .clusterReplicaExec(let options) = command {
            return try environment.clusterReplicaExecScope?(options) ?? .init(projectIdentifier: nil, resourceIdentifier: nil)
        }
        if case .clusterProjectStatus(let options) = command {
            return CLIControlAuthorizationScope(projectIdentifier: options.project.uuidString.lowercased(), resourceIdentifier: nil)
        }
        if case .clusterWorkerEvents(let options) = command {
            return CLIControlAuthorizationScope(projectIdentifier: nil, resourceIdentifier: options.node.uuidString.lowercased())
        }
        if case .clusterSecretPolicy(let options) = command {
            do {
                let scope = try environment.clusterNodeRoster?.secretPolicy.resolve(node: options.node, project: options.project)
                return CLIControlAuthorizationScope(
                    projectIdentifier: scope?.projectUUID?.uuidString.lowercased(),
                    resourceIdentifier: scope?.nodeUUID.uuidString.lowercased()
                )
            } catch ClusterSecretPolicyError.targetUnavailable {
                throw HostwrightDiagnostic(code: .daemonDenied, message: "The worker or project is unavailable for secret policy.")
            }
        }
        if case .nodeAdd(let options) = command, options.rejoin, let resolve = environment.rejoinWorkerUUID {
            guard let worker = try resolve(options.name) else {
                throw HostwrightDiagnostic(code: .daemonDenied, message: "The named worker is unavailable for re-enrollment.")
            }
            return CLIControlAuthorizationScope(projectIdentifier: nil, resourceIdentifier: worker.uuidString.lowercased())
        }
        if case .nodeMetadata(let options) = command {
            let node = try environment.clusterNodeRoster?.metadata.target(nameOrUUID: options.identifier)
            return CLIControlAuthorizationScope(projectIdentifier: nil, resourceIdentifier: node?.uuidString.lowercased())
        }
        if case .nodeDrainPreview(let options) = command {
            guard let worker = try environment.clusterWorkerRemovals?.workerUUID(nameOrUUID: options.identifier) else {
                return CLIControlAuthorizationScope(projectIdentifier: nil, resourceIdentifier: nil)
            }
            return CLIControlAuthorizationScope(
                projectIdentifier: options.projectUUID.uuidString.lowercased(), resourceIdentifier: worker.uuidString.lowercased()
            )
        }
        let explicitProject = option("--project", in: arguments)
        let explicitServices = options("--service", in: arguments)
        let manifestPath = manifestPath(for: command)
        let directProject = directProjectIdentifier(for: command)
        let composeProject = try composeAuthorizationProject(
            for: command,
            environment: environment
        )
        let projectStateID: String?
        if let composeProject {
            projectStateID = "project-\(composeProject)"
        } else if let directProject {
            projectStateID = directProject.hasPrefix("project-")
                ? directProject : "project-\(directProject)"
        } else if let explicitProject {
            projectStateID = explicitProject.hasPrefix("project-")
                ? explicitProject : "project-\(explicitProject)"
        } else if let manifestPath, !isComposeAuthorizationCommand(command) {
            let text = if case .explainPlacement = command {
                try hostwrightReadBoundedManifestText(
                    path: manifestPath, maximumBytes: ManifestParser.maximumUTF8Bytes, environment: environment
                )
            } else {
                try environment.readTextFile(manifestPath)
            }
            guard let project = try ManifestValidator.validated(text).project, !project.isEmpty else {
                throw HostwrightDiagnostic(
                    code: .manifestValidationFailed,
                    message: "The command manifest does not declare an authorization project."
                )
            }
            projectStateID = "project-\(project)"
        } else {
            projectStateID = nil
        }

        var projectIdentifier = projectStateID.map {
            HostwrightResourceUUID.legacy(kind: "project", identifier: $0)
        }

        var serviceNames = explicitServices
        if serviceNames.isEmpty, case .interactive(let options) = command {
            serviceNames = [try InteractiveOperationBuilder.requestedService(options)]
        } else if serviceNames.isEmpty, case .logs(let serviceName, _, _, _, _) = command {
            serviceNames = [serviceName]
        }
        guard let projectStateID,
              let stateDatabasePath = try stateDatabasePath(for: command, environment: environment),
              environment.fileExists(stateDatabasePath) else {
            return CLIControlAuthorizationScope(
                projectIdentifier: projectIdentifier,
                resourceIdentifier: nil
            )
        }
        let store = SQLiteStateStore(
            configuration: StateStoreConfiguration(explicitDatabasePath: stateDatabasePath)
        )
        return try StateUpgradeService(store: store)
            .withBoundedStateAccessWait(lockWaitMilliseconds: 30_000) {
                guard try store.schemaVersion() == HostwrightContractVersions.stateSchema else {
                    throw HostwrightDiagnostic(
                        code: .stateStoreUnavailable,
                        message: "The daemon state schema cannot establish the requested authorization scope."
                    )
                }
                if let project = try? store.desiredStates.loadProject(id: projectStateID) {
                    guard HostwrightResourceUUID.isValid(project.resourceUUID) else {
                        throw HostwrightDiagnostic(
                            code: .stateStoreUnavailable,
                            message: "The daemon state cannot establish the requested project UUID."
                        )
                    }
                    projectIdentifier = project.resourceUUID
                }
                guard serviceNames.count == 1 else {
                    return CLIControlAuthorizationScope(
                        projectIdentifier: projectIdentifier,
                        resourceIdentifier: nil
                    )
                }
                let matches = try store.ownership.loadAll().filter {
                    $0.projectID == projectStateID && $0.serviceName == serviceNames[0]
                }
                guard matches.count <= 1 else {
                    throw HostwrightDiagnostic(
                        code: .stateStoreUnavailable,
                        message: "The requested service has ambiguous authorization ownership."
                    )
                }
                return CLIControlAuthorizationScope(
                    projectIdentifier: projectIdentifier,
                    resourceIdentifier: matches.first?.resourceUUID
                )
            }
    }

    private static func isComposeAuthorizationCommand(_ command: CLICommand) -> Bool {
        switch command {
        case .exportStack, .planStackUpdate: true
        default: false
        }
    }

    public static func manifestPath(for command: CLICommand) -> String? {
        switch command {
        case .explainPlacement(let options): return options.manifestPath
        case .runtimeMigrate(let options): return options.manifestPath
        case .exportStack(let path, _), .validate(let path, _),
             .plan(let path, _, _), .status(let path, _, _, _),
             .apply(let path, _, _, _, _, _), .cleanup(let path, _, _, _, _):
            return path
        case .lifecycle(let options): return options.manifestPath
        case .interactive(let options): return options.manifestPath
        case .logs(_, let path, _, _, _): return path
        case .maintenance(let options):
            if case .preview(let path, _, _) = options.action { return path }
            return nil
        case .supportBundle(let options): return options.manifestPath
        case .diagnostics(_, _, _, let manifestPath): return manifestPath
        default: return nil
        }
    }

    private static func composeAuthorizationProject(
        for command: CLICommand,
        environment: CLIEnvironment
    ) throws -> String? {
        switch command {
        case .exportStack(let path, _):
            return try requiredManifestAuthorizationProject(
                path: path,
                environment: environment
            )
        case .planStackUpdate(let currentPath, let desiredPath, _):
            let current = try requiredManifestAuthorizationProject(
                path: currentPath,
                environment: environment
            )
            let desired = try requiredManifestAuthorizationProject(
                path: desiredPath,
                environment: environment
            )
            guard current == desired else {
                throw composeAuthorizationFailure()
            }
            return current
        default:
            return nil
        }
    }

    private static func requiredManifestAuthorizationProject(
        path: String,
        environment: CLIEnvironment
    ) throws -> String {
        do {
            let manifest = try ManifestParser.parse(
                hostwrightReadBoundedManifestText(
                    path: path,
                    maximumBytes: ManifestParser.maximumUTF8Bytes,
                    environment: environment
                )
            )
            guard let project = manifest.project, !project.isEmpty else {
                throw composeAuthorizationFailure()
            }
            return project
        } catch {
            throw composeAuthorizationFailure()
        }
    }

    private static func composeAuthorizationFailure() -> HostwrightDiagnostic {
        HostwrightDiagnostic(
            code: .controlAPIInvalid,
            message: "The Compose manifest cannot establish an exact Control API project scope."
        )
    }

    private static func directProjectIdentifier(for command: CLICommand) -> String? {
        switch command {
        case .events(_, let projectName, _, _, _),
             .recovery(_, _, let projectName, _):
            return projectName
        case .supportBundle(let options): return options.projectName
        case .diagnostics(_, _, let projectName, _): return projectName
        case .restartBudget(let options):
            switch options.action {
            case .status(let projectID): return projectID
            case .release(let projectID, _, _): return projectID
            }
        case .maintenance(let options):
            switch options.action {
            case .preview: return nil
            case .status(let projectID): return projectID
            case .cancel(let projectID, _), .override(let projectID, _, _): return projectID
            }
        default: return nil
        }
    }

    private static func stateDatabasePath(
        for command: CLICommand,
        environment: CLIEnvironment
    ) throws -> String? {
        let explicit: String?
        switch command {
        case .runtimeMigrate(let options): explicit = options.stateDatabasePath
        case .explainPlacement: explicit = nil
        case .status(_, let path, _, _), .apply(_, let path, _, _, _, _),
             .logs(_, _, _, let path, _), .events(let path, _, _, _, _),
             .recovery(_, let path, _, _), .cleanup(_, let path, _, _, _),
             .diagnostics(let path, _, _, _): explicit = path
        case .lifecycle(let options): explicit = options.stateDatabasePath
        case .interactive(let options): explicit = options.stateDatabasePath
        case .restartBudget(let options): explicit = options.stateDatabasePath
        case .maintenance(let options): explicit = options.stateDatabasePath
        case .supportBundle(let options): explicit = options.stateDatabasePath
        default: return nil
        }
        return try environment.localPathResolution(explicit).stateDatabasePath
    }

    private static func option(_ name: String, in arguments: [String]) -> String? {
        options(name, in: arguments).first
    }

    private static func options(_ name: String, in arguments: [String]) -> [String] {
        var values: [String] = []
        var index = 0
        while index < arguments.count {
            if arguments[index] == name, arguments.indices.contains(index + 1) {
                values.append(arguments[index + 1])
                index += 2
            } else {
                index += 1
            }
        }
        return values
    }
}
