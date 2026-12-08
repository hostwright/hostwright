import Foundation
import HostwrightCluster
import HostwrightCore
import HostwrightState

public enum DaemonRole: String, Equatable, Sendable {
    case standalone, control, worker
}

public struct DaemonConfiguration: Equatable, Sendable {
    public let mode: DaemonMode
    public let role: DaemonRole
    public let configPath: String
    public let stateStoreConfiguration: StateStoreConfiguration
    public var stateDatabasePath: String { stateStoreConfiguration.databasePath }
    public let lockFilePath: String
    public let cadenceSeconds: Int
    public let jitterSeconds: Int
    public let maxBackoffSeconds: Int
    public let maximumParallelism: Int
    public let maxIterations: Int?
    public let clusterHeartbeatPolicy: ClusterHeartbeatPolicy?
    public let clusterListenerPolicy: ClusterNodeListenerPolicy?
    public let clusterSecretDeliveryEnabled: Bool

    public init(
        mode: DaemonMode = .foregroundDev,
        role: DaemonRole = .standalone,
        configPath: String,
        stateDatabasePath: String,
        lockFilePath: String? = nil,
        cadenceSeconds: Int = 5,
        jitterSeconds: Int = 0,
        maxBackoffSeconds: Int = 300,
        maximumParallelism: Int = min(4, max(1, ProcessInfo.processInfo.activeProcessorCount)),
        maxIterations: Int? = nil,
        clusterHeartbeatPolicy: ClusterHeartbeatPolicy? = nil,
        clusterListenerPolicy: ClusterNodeListenerPolicy? = nil,
        clusterSecretDeliveryEnabled: Bool = false
    ) {
        self.mode = mode
        self.role = role
        self.configPath = configPath
        self.stateStoreConfiguration = StateStoreConfiguration(explicitDatabasePath: stateDatabasePath)
        self.lockFilePath = lockFilePath ?? "\(stateDatabasePath).hostwrightd.lock"
        self.cadenceSeconds = cadenceSeconds
        self.jitterSeconds = jitterSeconds
        self.maxBackoffSeconds = maxBackoffSeconds
        self.maximumParallelism = maximumParallelism
        self.maxIterations = maxIterations
        self.clusterHeartbeatPolicy = clusterHeartbeatPolicy
        self.clusterListenerPolicy = clusterListenerPolicy
        self.clusterSecretDeliveryEnabled = clusterSecretDeliveryEnabled
    }

    public init(
        mode: DaemonMode = .foregroundDev,
        role: DaemonRole = .standalone,
        configPath: String,
        stateStoreConfiguration: StateStoreConfiguration,
        lockFilePath: String,
        cadenceSeconds: Int = 5,
        jitterSeconds: Int = 0,
        maxBackoffSeconds: Int = 300,
        maximumParallelism: Int = min(4, max(1, ProcessInfo.processInfo.activeProcessorCount)),
        maxIterations: Int? = nil,
        clusterHeartbeatPolicy: ClusterHeartbeatPolicy? = nil,
        clusterListenerPolicy: ClusterNodeListenerPolicy? = nil,
        clusterSecretDeliveryEnabled: Bool = false
    ) {
        self.mode = mode
        self.role = role
        self.configPath = configPath
        self.stateStoreConfiguration = stateStoreConfiguration
        self.lockFilePath = lockFilePath
        self.cadenceSeconds = cadenceSeconds
        self.jitterSeconds = jitterSeconds
        self.maxBackoffSeconds = maxBackoffSeconds
        self.maximumParallelism = maximumParallelism
        self.maxIterations = maxIterations
        self.clusterHeartbeatPolicy = clusterHeartbeatPolicy
        self.clusterListenerPolicy = clusterListenerPolicy
        self.clusterSecretDeliveryEnabled = clusterSecretDeliveryEnabled
    }

    public func validate() throws {
        guard !clusterSecretDeliveryEnabled || role != .standalone else {
            throw DaemonError.invalidConfiguration("--cluster-secret-delivery requires --role control or --role worker.")
        }
        guard clusterHeartbeatPolicy == nil || role == .control else {
            throw DaemonError.invalidConfiguration("Node heartbeat grace requires --role control.")
        }
        guard clusterListenerPolicy == nil || role == .worker else {
            throw DaemonError.invalidConfiguration("The cluster listener requires --role worker.")
        }
        guard (role != .standalone && configPath.isEmpty)
                || !configPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DaemonError.invalidConfiguration("--config <path> is required.")
        }
        if mode == .managedService {
            do {
                guard try configPath.isEmpty || HostwrightLocalPathResolver.normalizedAbsolutePath(
                    configPath,
                    role: "managed daemon configuration"
                ) == configPath else {
                    throw DaemonError.invalidConfiguration(
                        "managed service configuration must be an absolute normalized path."
                    )
                }
            } catch let error as DaemonError {
                throw error
            } catch {
                throw DaemonError.invalidConfiguration(String(describing: error))
            }
            guard maxIterations == nil else {
                throw DaemonError.invalidConfiguration(
                    "--max-iterations is available only in foreground development mode."
                )
            }
        }
        do {
            try stateStoreConfiguration.validate()
            _ = try HostwrightLocalPathResolver.normalizedAbsolutePath(
                lockFilePath,
                role: "daemon lock"
            )
        } catch {
            throw DaemonError.invalidConfiguration(String(describing: error))
        }
        guard cadenceSeconds > 0 else {
            throw DaemonError.invalidConfiguration("--interval must be a positive integer.")
        }
        guard jitterSeconds >= 0 else {
            throw DaemonError.invalidConfiguration("--jitter must be zero or a positive integer.")
        }
        guard maxBackoffSeconds >= cadenceSeconds else {
            throw DaemonError.invalidConfiguration("--max-backoff must be greater than or equal to --interval.")
        }
        guard (1...32).contains(maximumParallelism) else {
            throw DaemonError.invalidConfiguration("--parallelism must be between 1 and 32.")
        }
        if cadenceSeconds + jitterSeconds > 5 {
            throw DaemonError.invalidConfiguration(
                "--interval plus --jitter must not exceed five seconds."
            )
        }
        if let maxIterations, maxIterations <= 0 {
            throw DaemonError.invalidConfiguration("--max-iterations must be a positive integer when provided.")
        }
    }
}
