import Foundation
import HostwrightCore
import HostwrightRuntime

public enum LifecycleCommandKind: String, CaseIterable, Equatable, Sendable {
    case up
    case down
    case run
    case start
    case stop
    case restart
    case rm
    case update
}

public struct LifecycleCLIOptions: Equatable, Sendable {
    public let command: LifecycleCommandKind
    public let manifestPath: String
    public let manifestSHA256: String?
    public let serviceNames: [String]
    public let stateDatabasePath: String?
    public let confirmationPlanSHA256: String?
    public let dryRun: Bool
    public let cluster: Bool
    public let runtimeProvider: RuntimeProviderSelection
    public let timeoutSeconds: Int
    public let parallelism: Int
    public let output: CLIOutputFormat
    public let operationIdempotencyKeySHA256: String?
    public let workloadProfileID: String?
    public let workloadProfileSHA256: String?

    public init(
        command: LifecycleCommandKind,
        manifestPath: String = HostwrightIdentity.manifestFileName,
        serviceNames: [String] = [],
        stateDatabasePath: String? = nil,
        confirmationPlanSHA256: String? = nil,
        dryRun: Bool,
        cluster: Bool = false,
        runtimeProvider: RuntimeProviderSelection = .automatic,
        timeoutSeconds: Int = 300,
        parallelism: Int = min(4, max(1, ProcessInfo.processInfo.activeProcessorCount)),
        output: CLIOutputFormat = .text,
        operationIdempotencyKeySHA256: String? = nil,
        workloadProfileID: String? = nil,
        workloadProfileSHA256: String? = nil,
        manifestSHA256: String? = nil
    ) {
        self.command = command
        self.manifestPath = manifestPath
        self.manifestSHA256 = manifestSHA256
        self.serviceNames = serviceNames
        self.stateDatabasePath = stateDatabasePath
        self.confirmationPlanSHA256 = confirmationPlanSHA256
        self.dryRun = dryRun
        self.cluster = cluster
        self.runtimeProvider = runtimeProvider
        self.timeoutSeconds = timeoutSeconds
        self.parallelism = parallelism
        self.output = output
        self.operationIdempotencyKeySHA256 = operationIdempotencyKeySHA256
        self.workloadProfileID = workloadProfileID
        self.workloadProfileSHA256 = workloadProfileSHA256
    }

    package var manifestPinArguments: [String] {
        manifestSHA256.map { ["--manifest-sha256", $0] } ?? []
    }

    func withOperationIdempotencyKeySHA256(_ key: String?) -> Self {
        Self(
            command: command, manifestPath: manifestPath, serviceNames: serviceNames,
            stateDatabasePath: stateDatabasePath, confirmationPlanSHA256: confirmationPlanSHA256,
            dryRun: dryRun, cluster: cluster, runtimeProvider: runtimeProvider, timeoutSeconds: timeoutSeconds,
            parallelism: parallelism, output: output,
            operationIdempotencyKeySHA256: operationIdempotencyKeySHA256 ?? key,
            workloadProfileID: workloadProfileID, workloadProfileSHA256: workloadProfileSHA256,
            manifestSHA256: manifestSHA256
        )
    }
}

enum LifecycleCLIParser {
    static let maximumTimeoutSeconds = 86_400

    static func parse(arguments: [String]) throws -> LifecycleCLIOptions {
        guard let rawCommand = arguments.first,
              let command = LifecycleCommandKind(rawValue: rawCommand) else {
            throw CLIUsageError("A supported lifecycle command is required.")
        }

        var manifestPath: String?
        var manifestSHA256: String?
        var serviceNames: [String] = []
        var stateDatabasePath: String?
        var confirmationPlanSHA256: String?
        var dryRun = false
        var cluster = false
        var runtimeProvider = RuntimeProviderSelection.automatic
        var runtimeProviderSelected = false
        var timeoutSeconds = 300
        var timeoutSelected = false
        var parallelism = min(4, max(1, ProcessInfo.processInfo.activeProcessorCount))
        var parallelismSelected = false
        var output = CLIOutputFormat.text
        var outputSelected = false
        var workloadProfileID: String?
        var workloadProfileSHA256: String?
        var index = 1

        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--service":
                guard index + 1 < arguments.count else {
                    throw CLIUsageError("\(rawCommand) requires one value after --service.")
                }
                let serviceName = arguments[index + 1]
                guard validServiceName(serviceName), !serviceNames.contains(serviceName) else {
                    throw CLIUsageError("\(rawCommand) service names must be unique bounded identifiers.")
                }
                serviceNames.append(serviceName)
                index += 2
            case "--state-db":
                stateDatabasePath = try uniqueValue(
                    existing: stateDatabasePath,
                    arguments: arguments,
                    index: index,
                    option: "--state-db",
                    command: rawCommand
                )
                index += 2
            case "--cluster":
                guard [.up, .down, .start, .stop, .restart, .rm, .run, .update].contains(command), !cluster else {
                    throw CLIUsageError("--cluster is available once on up, down, start, stop, restart, rm, run, and update.")
                }
                cluster = true
                index += 1
            case "--manifest-sha256":
                let digest = try uniqueValue(existing: manifestSHA256, arguments: arguments, index: index,
                                             option: argument, command: rawCommand)
                guard validSHA256(digest) else {
                    throw CLIUsageError("--manifest-sha256 requires an exact lowercase SHA-256.")
                }
                manifestSHA256 = digest
                index += 2
            case "--dry-run":
                guard !dryRun, confirmationPlanSHA256 == nil else {
                    throw CLIUsageError("\(rawCommand) accepts exactly one of --dry-run or --confirm-plan.")
                }
                dryRun = true
                index += 1
            case "--confirm-plan":
                guard !dryRun, confirmationPlanSHA256 == nil, index + 1 < arguments.count else {
                    throw CLIUsageError("\(rawCommand) accepts exactly one of --dry-run or --confirm-plan.")
                }
                let digest = arguments[index + 1]
                guard validSHA256(digest) else {
                    throw CLIUsageError("\(rawCommand) --confirm-plan requires the exact 64-character SHA-256 emitted by --dry-run.")
                }
                confirmationPlanSHA256 = digest
                index += 2
            case "--runtime-provider":
                guard !runtimeProviderSelected, index + 1 < arguments.count,
                      let selection = RuntimeProviderSelection(rawValue: arguments[index + 1]) else {
                    throw CLIUsageError("\(rawCommand) --runtime-provider requires auto, apple-cli, or containerization.")
                }
                runtimeProvider = selection
                runtimeProviderSelected = true
                index += 2
            case "--timeout":
                guard !timeoutSelected, index + 1 < arguments.count,
                      let value = Int(arguments[index + 1]),
                      (1...maximumTimeoutSeconds).contains(value) else {
                    throw CLIUsageError("\(rawCommand) --timeout must be between 1 and \(maximumTimeoutSeconds) seconds.")
                }
                timeoutSeconds = value
                timeoutSelected = true
                index += 2
            case "--parallelism":
                guard !parallelismSelected, index + 1 < arguments.count,
                      let value = Int(arguments[index + 1]),
                      (1...32).contains(value) else {
                    throw CLIUsageError("\(rawCommand) --parallelism must be between 1 and 32.")
                }
                parallelism = value
                parallelismSelected = true
                index += 2
            case "--workload-profile-id":
                workloadProfileID = try uniqueValue(
                    existing: workloadProfileID, arguments: arguments, index: index,
                    option: "--workload-profile-id", command: rawCommand)
                guard validServiceName(workloadProfileID!) else {
                    throw CLIUsageError("\(rawCommand) workload profile IDs must be bounded safe identifiers.")
                }
                index += 2
            case "--workload-profile-hash":
                workloadProfileSHA256 = try uniqueValue(
                    existing: workloadProfileSHA256, arguments: arguments, index: index,
                    option: "--workload-profile-hash", command: rawCommand)
                guard validSHA256(workloadProfileSHA256!) else {
                    throw CLIUsageError("\(rawCommand) workload profile hashes must be exact lowercase SHA-256 values.")
                }
                index += 2
            case "--json":
                guard !outputSelected else {
                    throw CLIUsageError("\(rawCommand) accepts one output selector.")
                }
                output = .json
                outputSelected = true
                index += 1
            case "--output":
                guard !outputSelected, index + 1 < arguments.count,
                      let selected = CLIOutputFormat(rawValue: arguments[index + 1]) else {
                    throw CLIUsageError("\(rawCommand) --output supports only text or json.")
                }
                output = selected
                outputSelected = true
                index += 2
            default:
                guard !argument.hasPrefix("-"), manifestPath == nil else {
                    throw CLIUsageError("\(rawCommand) does not support argument '\(argument)'.")
                }
                manifestPath = argument
                index += 1
            }
        }

        guard dryRun != (confirmationPlanSHA256 != nil) else {
            throw CLIUsageError("\(rawCommand) requires exactly one of --dry-run or --confirm-plan.")
        }
        guard manifestSHA256 == nil || cluster else {
            throw CLIUsageError("--manifest-sha256 requires --cluster.")
        }
        if command == .run {
            guard serviceNames.count == 1 else {
                throw CLIUsageError("run requires exactly one --service value.")
            }
            if cluster {
                guard !parallelismSelected || parallelism == 1 else {
                    throw CLIUsageError("run --cluster executes one instance and accepts only --parallelism 1.")
                }
                parallelism = 1
            }
        }
        guard (workloadProfileID == nil) == (workloadProfileSHA256 == nil) else {
            throw CLIUsageError("\(rawCommand) requires workload profile ID and hash together.")
        }

        return LifecycleCLIOptions(
            command: command,
            manifestPath: manifestPath ?? HostwrightIdentity.manifestFileName,
            serviceNames: serviceNames.sorted(),
            stateDatabasePath: stateDatabasePath,
            confirmationPlanSHA256: confirmationPlanSHA256,
            dryRun: dryRun,
            cluster: cluster,
            runtimeProvider: runtimeProvider,
            timeoutSeconds: timeoutSeconds,
            parallelism: parallelism,
            output: output,
            workloadProfileID: workloadProfileID,
            workloadProfileSHA256: workloadProfileSHA256,
            manifestSHA256: manifestSHA256
        )
    }

    private static func uniqueValue(
        existing: String?,
        arguments: [String],
        index: Int,
        option: String,
        command: String
    ) throws -> String {
        guard existing == nil, index + 1 < arguments.count else {
            throw CLIUsageError("\(command) accepts one value after \(option).")
        }
        let value = arguments[index + 1]
        guard !value.isEmpty, !value.hasPrefix("-") else {
            throw CLIUsageError("\(command) requires a value after \(option).")
        }
        return value
    }

    private static func validServiceName(_ value: String) -> Bool {
        value.range(
            of: "^[A-Za-z0-9](?:[A-Za-z0-9._-]{0,62}[A-Za-z0-9])?$",
            options: .regularExpression
        ) != nil
    }

    private static func validSHA256(_ value: String) -> Bool {
        value.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil
    }
}
