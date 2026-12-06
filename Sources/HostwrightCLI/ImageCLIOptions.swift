import HostwrightCluster
import HostwrightRuntime

public struct ImageCLIOptions: Equatable, Sendable {
    public let action: ImageCLIAction
    public let stateDatabasePath: String?
    public let runtimeProvider: RuntimeProviderSelection
    public let output: CLIOutputFormat
    package let clusterNodeIdentifier: String?

    public init(
        action: ImageCLIAction,
        stateDatabasePath: String?,
        runtimeProvider: RuntimeProviderSelection,
        output: CLIOutputFormat,
        clusterNodeIdentifier: String? = nil
    ) {
        self.action = action
        self.stateDatabasePath = stateDatabasePath
        self.runtimeProvider = runtimeProvider
        self.output = output
        self.clusterNodeIdentifier = clusterNodeIdentifier
    }
}

extension ImageCLIOptions {
    static func parseWorkerPull(_ arguments: [String]) throws -> Self {
        let usage = CLIUsageError(
            "Use image pull <digest-pinned-reference> --node <name|UUID> [--platform <os/arch>] [--runtime-provider <provider>] [--json]."
        )
        var node: String?
        var reference: String?
        var platform: String?
        var provider: RuntimeProviderSelection?
        var output: CLIOutputFormat?
        var index = 2
        while arguments.indices.contains(index) {
            let argument = arguments[index]
            let next = arguments.indices.contains(index + 1) ? arguments[index + 1] : nil
            switch argument {
            case "--node" where node == nil:
                guard let next else { throw usage }
                node = try CLICommand.validatedNodeIdentifier(next)
                index += 2
            case "--platform" where platform == nil:
                guard let next, (try? RuntimeImageLifecycleContract.parsedPlatform(next)) != nil else { throw usage }
                platform = next
                index += 2
            case "--runtime-provider" where provider == nil:
                guard let next, let value = RuntimeProviderSelection(rawValue: next) else { throw usage }
                provider = value
                index += 2
            case "--json" where output == nil:
                output = .json
                index += 1
            case "--output" where output == nil:
                output = try CLICommand.parseOutputValue(arguments: arguments, index: index, commandName: "image pull")
                index += 2
            default:
                guard reference == nil, !argument.hasPrefix("-"),
                      (try? ClusterWorkerImagePullRequest.pinnedDigest(for: argument)) != nil else { throw usage }
                reference = argument
                index += 1
            }
        }
        guard let node, let reference else { throw usage }
        return Self(action: .pull(reference: reference, scheme: .https, progress: .none, platform: platform, offline: false),
                    stateDatabasePath: nil, runtimeProvider: provider ?? .automatic, output: output ?? .text, clusterNodeIdentifier: node)
    }
}
