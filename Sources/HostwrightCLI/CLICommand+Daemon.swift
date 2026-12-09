import HostwrightDaemonCore

extension CLICommand {
    static func daemonCommand(arguments: [String]) throws -> CLICommand {
        guard arguments.count >= 2 else {
            throw CLIUsageError(
                "daemon requires bootstrap-identities, status, install, validate, bootstrap, start, stop, kickstart, upgrade, rollback, disable, repair, or uninstall."
            )
        }
        let action: DaemonCLIAction
        if arguments[1] == "bootstrap-identities" {
            action = .bootstrapIdentities
        } else if arguments[1] == "status" {
            action = .status
        } else if let operation = DaemonLifecycleOperation(rawValue: arguments[1]) {
            action = .lifecycle(operation)
        } else {
            throw CLIUsageError("daemon does not support operation '\(arguments[1])'.")
        }

        var daemonExecutablePath: String?
        var configPath: String?
        var workerRole = false
        var clusterSecretDeliveryEnabled = false
        var workerBinding: [String: String] = [:]
        var allowedPeers: [String] = []
        var output: CLIOutputFormat = .text
        var outputSelected = false
        var index = 2
        while index < arguments.count {
            switch arguments[index] {
            case "--daemon-executable":
                guard daemonExecutablePath == nil, index + 1 < arguments.count else {
                    throw CLIUsageError(
                        "daemon \(arguments[1]) accepts one value after --daemon-executable."
                    )
                }
                daemonExecutablePath = arguments[index + 1]
                index += 2
            case "--config":
                guard configPath == nil, index + 1 < arguments.count else {
                    throw CLIUsageError(
                        "daemon \(arguments[1]) accepts one value after --config."
                    )
                }
                configPath = arguments[index + 1]
                index += 2
            case "--role":
                guard !workerRole, index + 1 < arguments.count, arguments[index + 1] == DaemonRole.worker.rawValue else {
                    throw CLIUsageError("daemon install accepts --role worker once.")
                }
                workerRole = true
                index += 2
            case "--cluster-secret-delivery":
                guard !clusterSecretDeliveryEnabled else {
                    throw CLIUsageError("daemon install accepts --cluster-secret-delivery once.")
                }
                clusterSecretDeliveryEnabled = true
                index += 1
            case "--cluster-bind-interface", "--cluster-bind-address", "--cluster-bind-port":
                let flag = arguments[index]
                guard workerBinding[flag] == nil, index + 1 < arguments.count else {
                    throw CLIUsageError("daemon install accepts one value after \(flag).")
                }
                workerBinding[flag] = arguments[index + 1]
                index += 2
            case "--cluster-allow-peer":
                guard index + 1 < arguments.count else { throw CLIUsageError("--cluster-allow-peer requires a CIDR.") }
                allowedPeers.append(arguments[index + 1])
                index += 2
            case "--json":
                guard !outputSelected else {
                    throw CLIUsageError("daemon \(arguments[1]) accepts one output selector.")
                }
                output = .json
                outputSelected = true
                index += 1
            case "--output":
                guard !outputSelected else {
                    throw CLIUsageError("daemon \(arguments[1]) accepts one output selector.")
                }
                output = try parseOutputValue(
                    arguments: arguments,
                    index: index,
                    commandName: "daemon \(arguments[1])"
                )
                outputSelected = true
                index += 2
            default:
                throw CLIUsageError(
                    "daemon \(arguments[1]) does not support argument '\(arguments[index])'."
                )
            }
        }

        let acceptsInputs: Bool
        switch action {
        case .lifecycle(.install), .lifecycle(.upgrade):
            acceptsInputs = true
        default:
            acceptsInputs = false
        }
        if acceptsInputs {
            guard let daemonExecutablePath,
                  daemonExecutablePath.hasPrefix("/"),
                  let configPath,
                  configPath.hasPrefix("/") else {
                throw CLIUsageError(
                    "daemon \(arguments[1]) requires --daemon-executable <absolute-path> and --config <absolute-path>."
                )
            }
        } else if daemonExecutablePath != nil || configPath != nil {
            throw CLIUsageError(
                "daemon \(arguments[1]) does not accept --daemon-executable or --config."
            )
        }
        let workerListener: DaemonWorkerListenerConfiguration?
        if workerRole || clusterSecretDeliveryEnabled || !workerBinding.isEmpty || !allowedPeers.isEmpty {
            guard action == .lifecycle(.install), workerRole, let interface = workerBinding["--cluster-bind-interface"],
                  let address = workerBinding["--cluster-bind-address"],
                  let port = workerBinding["--cluster-bind-port"].flatMap(UInt16.init),
                  let validated = try? DaemonWorkerListenerConfiguration(interface: interface, address: address, port: port,
                                                                           allowedPeerCIDRs: allowedPeers,
                                                                           clusterSecretDeliveryEnabled: clusterSecretDeliveryEnabled) else {
                throw CLIUsageError("Worker installation requires --role worker, interface, address, port, and at least one peer CIDR.")
            }
            workerListener = validated
        } else {
            workerListener = nil
        }
        return .daemon(
            options: DaemonCLIOptions(
                action: action,
                daemonExecutablePath: daemonExecutablePath,
                configPath: configPath,
                output: output,
                workerListener: workerListener
            )
        )
    }
}
