#if HOSTWRIGHT_TEST_RUNTIME
import Darwin
import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightCore
import HostwrightDaemonCore
import HostwrightManifest
import HostwrightRuntime
import HostwrightSecrets
import HostwrightStorage
import Security
import Synchronization

enum HostwrightTestRuntimeCommand {
    private static let usage = """
        Usage: hostwrightd --test-runtime --node-home <private-directory> [--node-keychain] --foreground --config <hostwright.yaml> [options]
        hostwrightd --test-runtime --node-home <private-directory> --inspect-recorded-placement <placement-uuid>
        The manifest, daemon state, and recording history belong to this node home.
        --node-keychain requires an unlocked worker.keychain-db in the worker home (no secret delivery).
        Inbound worker stand-ins use stand-in-services.json (recording-inbound-network-v1).
        Approved proof workloads support loopback readiness (recording-readiness-v1).
        Rehearsal rollout requires two pins in recording-rollout-images.json (recording-rollout-v1).
        VM-local routes to control services require stand-in-gateway.json (recording-outbound-v1).

        """

    static func run(arguments: [String], shutdownToken: DaemonShutdownToken) async -> DaemonProcessResult {
        if arguments == ["--help"] {
            return DaemonProcessResult(standardOutput: usage)
        }
        do {
            if arguments.count == 4, arguments[0] == "--node-home", arguments[2] == "--inspect-recorded-placement",
               let placement = UUID(uuidString: arguments[3]) {
                let home = try validatedHome(arguments[1])
                let runtime = HostwrightTestRecordingRuntime(homeDirectory: home, useLifecycleBinding: true)
                return try await runtime.inspectRecording(placement)
            }
            let node = try node(arguments: arguments)
            return await node.run(shutdownToken: shutdownToken) {
                try HostwrightDaemonControlService.make(
                    configuration: $0, commandEnvironment: node.environment,
                    clusterKeychain: try node.keychainHome.map { try openWorkerKeychain(in: $0) }
                )
            }
        } catch {
            let message = RuntimeRedactionPolicy.default.redact(String(describing: error))
            return DaemonProcessResult(standardError: "\(message)\n", exitCode: 64)
        }
    }

    struct Node: Sendable {
        let configuration: DaemonConfiguration
        let keychainHome: URL?
        let runtime: HostwrightTestRecordingRuntime
        let environment: CLIEnvironment
        let readConfiguration: @Sendable (
            String, DaemonConfigurationTargetKind, DaemonConfigurationTarget?
        ) throws -> DaemonConfigurationSnapshot

        func run(
            shutdownToken: DaemonShutdownToken,
            controlServiceFactory: (@Sendable (DaemonConfiguration) throws -> any DaemonControlServing)?
        ) async -> DaemonProcessResult {
            await HostwrightDaemonMain.run(
                configuration: configuration,
                runtimeAdapter: runtime,
                reconciliationDriver: LocalLifecycleDaemonReconciler(environment: environment),
                shutdownToken: shutdownToken,
                controlServiceFactory: controlServiceFactory,
                startsWorkerNetworkHelper: false,
                readConfiguration: readConfiguration
            )
        }
    }

    static func node(arguments: [String]) throws -> Node {
        guard arguments.count > 2, arguments[0] == "--node-home",
              !arguments.dropFirst(2).contains(where: {
                  ["--state-db", "--lock-file", "--service"].contains($0)
              }) else {
            throw DaemonError.invalidConfiguration(usage)
        }
        let home = try validatedHome(arguments[1])
        let isolated = arguments[2] == "--node-keychain"
        let overrides = [
            HostwrightLocalPathResolver.applicationSupportOverride: home.appendingPathComponent("support").path,
            HostwrightLocalPathResolver.cacheOverride: home.appendingPathComponent("cache").path,
            HostwrightLocalPathResolver.logOverride: home.appendingPathComponent("logs").path
        ]
        let command = try DaemonCommand.parse(
            arguments: Array(arguments.dropFirst(isolated ? 3 : 2)),
            homeDirectory: home.path,
            environment: overrides
        )
        guard case .run(let configuration) = command, configuration.mode == .foregroundDev,
              let resolution = configuration.stateStoreConfiguration.localPathResolution else {
            throw DaemonError.invalidConfiguration(usage)
        }

        // The injected Keychain would also change the recording secret backend.
        // Keep this option specific to membership on isolated loopback workers.
        if isolated && (configuration.role != .worker || configuration.clusterSecretDeliveryEnabled) {
            throw DaemonError.invalidConfiguration(usage)
        }
        let manifestPath = try HostwrightLocalPathResolver.normalizedAbsolutePath(
            configuration.configPath, role: "rehearsal manifest"
        )
        guard manifestPath == configuration.configPath,
              URL(fileURLWithPath: manifestPath).deletingLastPathComponent().path == home.path else {
            throw DaemonError.invalidConfiguration("The rehearsal manifest must be a file in the node home.")
        }
        let read: @Sendable (String, DaemonConfigurationTargetKind, DaemonConfigurationTarget?) throws
            -> DaemonConfigurationSnapshot = { path, kind, expected in
            guard path == manifestPath, kind == .manifest else {
                throw DaemonError.invalidConfiguration("The recording daemon reads only its configured manifest.")
            }
            let snapshot = try SecureDaemonConfigurationReader.read(path: path, kind: kind, expected: expected)
            try validateRehearsalManifest(ManifestValidator.validated(snapshot.text))
            return snapshot
        }
        _ = try read(manifestPath, .manifest, nil)

        let services = try configuration.role == .worker ? RecordingServiceMap.load(home: home) : RecordingServiceMap()
        let outbound = try configuration.role == .worker
            ? RecordingGateway.load(home: home, address: configuration.clusterListenerPolicy?.address, inbound: services) : nil
        let runtime = HostwrightTestRecordingRuntime(homeDirectory: home, useLifecycleBinding: true,
            serviceMap: services, outbound: outbound)
        let storageRoot = home.appendingPathComponent("storage", isDirectory: true)
        let storage = try RecordingNodeStorage(root: storageRoot)
        let rollout = configuration.role == .worker
            ? try RecordingRolloutHelper(home: home, services: services)?.adapter() : nil
        var environment = CLIEnvironment(
            fileExists: { FileManager.default.fileExists(atPath: $0) },
            readTextFile: { try read($0, .manifest, nil).text },
            writeTextFile: { _, _ in throw unsupportedHostEffect },
            writeNewTextFile: { _, _ in throw unsupportedHostEffect },
            executablePath: { _ in nil },
            localPathResolution: { explicitPath in
                if let explicitPath, explicitPath != configuration.stateDatabasePath {
                    throw DaemonError.invalidConfiguration("The state path must match the recording daemon's node.")
                }
                return resolution
            },
            runtimeAdapter: { runtime },
            runtimeAdapterForProvider: { provider in
                if provider == .appleContainerization, let rollout { return rollout }
                guard provider == HostwrightTestRecordingRuntime.lifecycleBinding else { throw unsupportedHostEffect }
                return runtime
            },
            networkProviderForProvider: { provider in
                guard configuration.role == .worker, provider == HostwrightTestRecordingRuntime.lifecycleBinding else {
                    throw unsupportedHostEffect
                }
                return runtime
            },
            runtimeProviderProbes: {
                guard let primary = try? await runtime.capabilitySnapshot() else { return [] }
                let cli = RuntimeProviderProbeResult.available(primary)
                guard let rollout, let snapshot = try? await rollout.capabilitySnapshot() else {
                    return [cli, .unavailable(.appleContainerization, reason: .helperHandshakeUnavailable)]
                }
                return [cli, .available(snapshot)]
            },
            storageProvider: { storage },
            storageProviderRootURL: { storageRoot },
            swiftVersion: { nil },
            platformSnapshot: { .current },
            operatingSystemDescription: { ProcessInfo.processInfo.operatingSystemVersionString }
        )
        if configuration.role == .worker {
            environment.clusterWorkerResetRuntimeMode = .isolatedRecording
            if configuration.clusterSecretDeliveryEnabled {
                environment.clusterWorkerSecretStorage = recordingSecretStorage()
                // Allow one local S5 export without enabling general file writes on the recording daemon.
                environment.recordingDiagnosticsWriter = { path, text in
                    guard path == home.appendingPathComponent("diagnostics.txt").path,
                          try validatedHome(home.path) == home else { throw unsupportedHostEffect }
                    try CLIEnvironment.live.writeNewTextFile(path, text)
                }
            }
        }
        return Node(
            configuration: configuration,
            keychainHome: isolated ? home : nil,
            runtime: runtime,
            environment: environment,
            readConfiguration: read
        )
    }

    static func openWorkerKeychain(in home: URL) throws -> SecKeychain {
        let path = home.appendingPathComponent("worker.keychain-db").path
        var metadata = stat()
        guard lstat(path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_uid == geteuid(), metadata.st_nlink == 1, metadata.st_mode & 0o777 == 0o600 else {
            throw DaemonError.invalidConfiguration("Expected a private, single-link worker.keychain-db.")
        }
        var opened: SecKeychain?
        var status: SecKeychainStatus = 0
        guard path.withCString({ SecKeychainOpen($0, &opened) }) == errSecSuccess, let opened,
              SecKeychainGetStatus(opened, &status) == errSecSuccess,
              status & UInt32(kSecUnlockStateStatus) != 0 else {
            throw DaemonError.invalidConfiguration("The worker Keychain must already be unlocked.")
        }
        return opened
    }

    private static func recordingSecretStorage() -> ClusterWorkerSecretInstallation.Storage {
        let values = Mutex<[UUID: HostwrightSecretValue]>([:])
        let validate: @Sendable (HostwrightSecretReference, UUID) throws -> Void = { reference, item in
            guard reference == (try ClusterWorkerSecretItem.reference(item)) else {
                throw SecretStoreError.unmanaged("The rehearsal item must match its worker binding.")
            }
        }
        return .init(
            read: { reference, item in
                try validate(reference, item)
                guard let value = values.withLock({ $0[item] }) else {
                    throw SecretStoreError.notFound("The rehearsal item is absent.")
                }
                return value
            },
            create: { reference, value, item in
                try validate(reference, item)
                try values.withLock {
                    guard $0[item] == nil else {
                        throw SecretStoreError.duplicate("The rehearsal item already exists.")
                    }
                    $0[item] = value
                }
            },
            delete: { reference, item in
                try validate(reference, item)
                values.withLock { $0[item] = nil }
            }
        )
    }

    private static let unsupportedHostEffect = RuntimeAdapterError.mutationUnavailableByPolicy(
        "The recording daemon cannot perform this host effect."
    )

    private static func validatedHome(_ raw: String) throws -> URL {
        let path = try HostwrightLocalPathResolver.normalizedAbsolutePath(raw, role: "rehearsal node home")
        let canonical = try SecureExecutableResolver.verifyWorkingDirectory(path: path)
        var metadata = stat()
        guard canonical == path, path != FileManager.default.homeDirectoryForCurrentUser.path,
              lstat(path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFDIR,
              metadata.st_uid == geteuid(), metadata.st_mode & 0o777 == 0o700 else {
            throw DaemonError.invalidConfiguration("The recording daemon requires a dedicated, owner-only node home.")
        }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    private static func validateRehearsalManifest(_ manifest: HostwrightManifest) throws {
        guard manifest.volumes.isEmpty, manifest.networks.isEmpty, manifest.ingress.isEmpty,
              manifest.certificates.isEmpty, manifest.tunnels.isEmpty,
              manifest.imageTrust == nil, manifest.imageSBOM == nil,
              manifest.imageVulnerability == nil, manifest.imageProvenance == nil,
              manifest.services.allSatisfy({ service in
                  service.volumes.isEmpty && service.mounts.isEmpty && service.networks.isEmpty &&
                      service.networkPolicy == nil && service.ports.isEmpty && service.publishedPorts.isEmpty &&
                      service.publishedSockets.isEmpty && service.hostAccess.isEmpty && service.secretEnv.isEmpty &&
                      service.health == nil && service.probes == HostwrightProbes() && service.hooks == HostwrightHooks()
              }) else {
            throw DaemonError.invalidConfiguration(
                "The recording daemon accepts stateless workloads without host resources, secrets, probes, or hooks."
            )
        }
    }
}

private struct RecordingNodeStorage: StorageProviderSPI {
    private struct Route: Decodable { let operation: StorageProviderOperation }

    private let provider: LocalStorageProvider

    init(root: URL) throws {
        let unavailableSecrets = UnavailableKeychainSecretStore()
        provider = try LocalStorageProvider(rootURL: root,
            backupKeyResolver: StorageBackupSecretStoreKeyResolver(store: unavailableSecrets),
            backupRemoteSecretStore: unavailableSecrets)
    }

    func descriptor() async throws -> StorageProviderDescriptor { try await provider.descriptor() }

    func invoke(canonicalRequest: Data) async throws -> Data {
        guard canonicalRequest.count <= StorageProviderContract.maximumRequestBytes else {
            throw StorageProviderProtocolError.requestTooLarge(maximumBytes: StorageProviderContract.maximumRequestBytes)
        }
        switch try JSONDecoder().decode(Route.self, from: canonicalRequest).operation {
        case .create, .observe, .attach, .detach:
            return try await provider.invoke(canonicalRequest: canonicalRequest)
        default:
            throw DaemonError.invalidConfiguration("The recording daemon accepts only named-volume lifecycle operations.")
        }
    }

    func cancel(requestID: UUID) async { await provider.cancel(requestID: requestID) }
}
#endif
