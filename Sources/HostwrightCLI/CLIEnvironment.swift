import CryptoKit
import Darwin
import Dispatch
import Foundation
import HostwrightCluster
import HostwrightControlPlane
import HostwrightControlSecurity
import HostwrightCore
import HostwrightDaemonCore
import HostwrightHealth
import HostwrightManifest
import HostwrightObservability
import HostwrightRegistry
import HostwrightRuntime
import HostwrightSecrets
import HostwrightState
import HostwrightStorage

package struct ClusterLifecycleCaller: Sendable {
    package let request: ControlRequestEnvelope
    package let actor: LocalSubject

    package init(request: ControlRequestEnvelope, actor: LocalSubject) {
        self.request = request
        self.actor = actor
    }
}

public struct CLIEnvironment: @unchecked Sendable {
    package var clusterRecoveryStatus: ClusterRestoreRecoveryStatusRepository?
    package var clusterRecoveryChange: (@Sendable (ClusterRecoveryChange) throws -> Int64)?
    package var authorizedClusterRecoveryChange: ClusterRecoveryChange?
    package var initializeCluster: (@Sendable () throws -> ClusterControlIdentity)?
    package var issueClusterInvitation: (@Sendable (String, String?, Bool, UUID?) throws -> Void)?
    package var authorizedRejoinWorkerUUID: UUID?
    package var joinClusterWorker: (@Sendable (Data, Bool) async throws -> ClusterWorkerJoinResult)?
    package var rejoinWorkerUUID: (@Sendable (String) throws -> UUID?)?
    package var clusterWorkerReset: ClusterWorkerReset?
    package var clusterWorkerResetRuntimeMode: ClusterWorkerReset.RuntimeMode = .production
    package func authorizingClusterLifecycle(as subject: String, caller: ClusterLifecycleCaller? = nil) -> Self {
        var copy = self
        copy.clusterLifecycleSubjectID = subject
        copy.clusterLifecycleCaller = caller
        return copy
    }

    package var clusterLifecycleSubjectID: String?
    package var clusterLifecycleCaller: ClusterLifecycleCaller?
    package var clusterReplicaLogScope: (@Sendable (ClusterReplicaLogOptions) throws -> CLIControlAuthorizationScope)?
    package var readClusterReplicaLogs: (@Sendable (ClusterReplicaLogOptions, ClusterLifecycleCaller) async throws -> CLIRunResult)?
    package var clusterReplicaExecScope: (@Sendable (ClusterReplicaExecOptions) throws -> CLIControlAuthorizationScope)?
    package var executeClusterReplica: (@Sendable (ClusterReplicaExecOptions, ClusterLifecycleCaller) async throws -> CLIRunResult)?
    package var clusterReplacementStatus: (@Sendable (UUID, UUID, CLIOutputFormat) throws -> CLIRunResult)?
    package var clusterAutoReplacementPolicy: (@Sendable (ClusterAutoReplacementPolicyOptions, ClusterLifecycleCaller) throws -> Bool)?
    package var clusterProjectStatus: (@Sendable (ClusterProjectStatusOptions, ClusterLifecycleCaller) async throws -> CLIRunResult)?
    package var clusterWorkerEvents: (@Sendable (ClusterWorkerEventsOptions, ClusterLifecycleCaller) throws -> HostwrightEventStreamPage)?
    package var runClusterCleanup: (@Sendable (ClusterCleanupRequest, ClusterLifecycleCaller) async throws -> CLIRunResult?)?
    package var runClusterLifecycle: (@Sendable (LifecycleCLIOptions, String, String, ClusterLifecycleCaller?) async throws -> CLIRunResult)?
    package var authorizedClusterImageWorker: UUID?
    package var pullClusterImage: (@Sendable (ImageCLIOptions, UUID, ClusterLifecycleCaller) async throws -> CLIRunResult)?
    package var clusterNodeRoster: ClusterNodeRepository?
    package var authorizedClusterSecretPolicyScope: ClusterSecretPolicyScope?
    package var clusterWorkerRemovals: ClusterWorkerRemovalRepository?
    package var revokeClusterWorker: (@Sendable (UUID, ClusterWorkerRemovalAuthority, UUID) async throws -> ClusterWorkerRemovalIntent)?
    package var authorizedClusterNodeMetadataTarget: UUID?
    package var previewClusterDrain: (@Sendable (UUID, UUID, CLIOutputFormat, ClusterLifecycleCaller?) async throws -> CLIRunResult)?
    package var confirmClusterDrain: (@Sendable (UUID, UUID, String, CLIOutputFormat, ClusterLifecycleCaller) async throws -> CLIRunResult)?
    package var authorizedClusterDrainScope: CLIControlAuthorizationScope?
    public var interactiveOutputByteLimit: Int? = nil
    package var explainClusterPlacement: (@Sendable (HostwrightManifest, String) throws -> PlacementExplanation)?
    public var lifecycleScheduler: LifecycleSchedulerContext? = nil
    public var lifecycleOperationIdempotencyKeySHA256: String? = nil
    public var fileExists: (String) -> Bool
    public var readTextFile: (String) throws -> String
    public var readBoundedTextFile: (String, Int) throws -> String
    package var readPinnedManifest: ((String, Int, String) throws -> String)?

    package func approvedManifest(path: String, maximumBytes: Int, sha256: String) throws -> String {
        guard let readPinnedManifest else {
            throw HostwrightDiagnostic(code: .manifestValidationFailed, message: "Pinned manifest input is unavailable.")
        }
        return try readPinnedManifest(path, maximumBytes, sha256)
    }
    public var writeTextFile: (String, String) throws -> Void
    #if HOSTWRIGHT_TEST_RUNTIME
    package var recordingDiagnosticsWriter: ((String, String) throws -> Void)?
    #endif
    public var writeNewTextFile: (String, String) throws -> Void
    public var executablePath: (String) -> String?
    public var localPathResolution: (String?) throws -> HostwrightLocalPathResolution
    public var runtimeAdapter: @Sendable () -> any RuntimeAdapter
    public var runtimeAdapterForProvider: @Sendable (RuntimeProviderID) throws -> any RuntimeAdapter
    public var networkProviderForProvider:
        @Sendable (RuntimeProviderID) throws -> any RuntimeNetworkProvider
    public var runtimeProviderProbes: @Sendable () async -> [RuntimeProviderProbeResult]
    package var clusterSecretDeliveryEnabled: Bool?
    package var clusterWorkerSecretStorage: ClusterWorkerSecretInstallation.Storage?
    public var secretStore: () -> any SecretStore
    public var secretResolver: () -> any HostwrightSecretResolving
    public var secretManager: () -> any SecretManager
    public var storageProvider:
        @Sendable () async throws -> any StorageProviderSPI
    public var storageProviderRootURL: @Sendable () -> URL
    public var readSecretInput: () throws -> Data
    public var registryTransport: () -> any RegistrySynchronousHTTPTransporting
    public var registryCredentialDocuments: () throws -> [DockerCredentialConfigurationDocument]
    public var registryCredentialHelperResolver: () -> any DockerCredentialHelperResolving
    public var registryDate: @Sendable () -> Date
    public var imageTrustVerification: @Sendable (
        String,
        Data,
        String,
        [SigstoreBundleEvidence],
        ImageTrustVerificationPolicy
    ) throws -> ImageTrustVerificationResult
    public var swiftVersion: () -> String?
    public var platformSnapshot: () -> PlatformSnapshot
    public var operatingSystemDescription: () -> String
    public var resourceSnapshot: () -> ResourceIntelligenceSnapshot?
    public var doctorSystemSnapshot: () -> DoctorSystemSnapshot
    public var benchmarkHostSnapshot: () -> BenchmarkHostSnapshot
    public var benchmarkDate: () -> Date
    public var benchmarkMonotonicNanoseconds: () -> UInt64
    public var benchmarkSleep: (TimeInterval) -> Void
    public var benchmarkUUID: () -> UUID
    public var benchmarkNotice: (String) -> Void
    public var daemonLifecycleController: () -> DaemonLifecycleController
    public var controlIdentityBootstrap: (Bool) throws -> Void
    public var observabilitySink: any HostwrightLogSinking
    public var observabilityCorrelationID: () -> String
    public var observabilityStatus: () -> HostwrightObservabilityStatus
    public var eventWatchMonotonicNow: () -> UInt64
    public var eventWatchSleep: (TimeInterval) -> Void
    public var eventWatchCancelled: () -> Bool
    public var metricsDate: @Sendable () -> Date
    public var metricsCancelled: () -> Bool
    public var metricsExport: (
        Data, String, Int, @escaping () -> Bool
    ) throws -> (outputSHA256: String, outputBytes: UInt64)
    public var traceDate: @Sendable () -> Date
    public var traceCancelled: () -> Bool
    public var supportDate: @Sendable () -> Date
    public var supportCancelled: () -> Bool
    public var supportLogs: @Sendable () -> HostwrightSupportLogCollection
    public var supportEncrypt: @Sendable (Data, String) throws -> Data

    public init(
        fileExists: @escaping (String) -> Bool,
        readTextFile: @escaping (String) throws -> String,
        readBoundedTextFile: ((String, Int) throws -> String)? = nil,
        readPinnedManifest: ((String, Int, String) throws -> String)? = nil,
        writeTextFile: @escaping (String, String) throws -> Void,
        writeNewTextFile: @escaping (String, String) throws -> Void = { path, text in
            try hostwrightCreateNewTextFile(path: path, text: text)
        },
        executablePath: @escaping (String) -> String?,
        localPathResolution: @escaping (String?) throws -> HostwrightLocalPathResolution = { explicitPath in
            try HostwrightLocalPathResolver.resolve(explicitStateDatabasePath: explicitPath)
        },
        runtimeAdapter: @escaping @Sendable () -> any RuntimeAdapter = { RuntimeAdapterFactory.defaultLocal() },
        runtimeAdapterForProvider: (@Sendable (RuntimeProviderID) throws -> any RuntimeAdapter)? = nil,
        networkProviderForProvider:
            (@Sendable (RuntimeProviderID) throws -> any RuntimeNetworkProvider)? = nil,
        runtimeProviderProbes: (@Sendable () async -> [RuntimeProviderProbeResult])? = nil,
        secretStore: @escaping () -> any SecretStore = { UnavailableKeychainSecretStore() },
        secretResolver: (() -> any HostwrightSecretResolving)? = nil,
        secretManager: @escaping () -> any SecretManager = {
            UnavailableKeychainSecretManager()
        },
        storageProvider:
            (@Sendable () async throws -> any StorageProviderSPI)? = nil,
        storageProviderRootURL:
            (@Sendable () -> URL)? = nil,
        readSecretInput: @escaping () throws -> Data = {
            throw SecretStoreError.backendUnavailable(
                "Secret input is unavailable in this execution environment."
            )
        },
        registryTransport: @escaping () -> any RegistrySynchronousHTTPTransporting = {
            SynchronousURLSessionRegistryTransport()
        },
        registryCredentialDocuments: @escaping () throws -> [DockerCredentialConfigurationDocument] = {
            try RegistryCredentialDocumentLoader.loadDefault()
        },
        registryCredentialHelperResolver: @escaping () -> any DockerCredentialHelperResolving = {
            SecureDockerCredentialHelperResolver()
        },
        registryDate: @escaping @Sendable () -> Date = { Date() },
        imageTrustVerification: @escaping @Sendable (
            String,
            Data,
            String,
            [SigstoreBundleEvidence],
            ImageTrustVerificationPolicy
        ) throws -> ImageTrustVerificationResult = {
            executablePath,
            subjectManifest,
            subjectDigest,
            bundles,
            policy in
            try CosignImageTrustVerifier(
                executablePath: executablePath
            ).verify(
                subjectManifest: subjectManifest,
                subjectDigest: subjectDigest,
                bundles: bundles,
                policy: policy
            )
        },
        swiftVersion: @escaping () -> String?,
        platformSnapshot: @escaping () -> PlatformSnapshot,
        operatingSystemDescription: @escaping () -> String,
        resourceSnapshot: @escaping () -> ResourceIntelligenceSnapshot? = { nil },
        doctorSystemSnapshot: @escaping () -> DoctorSystemSnapshot = { .unavailable() },
        benchmarkHostSnapshot: @escaping () -> BenchmarkHostSnapshot = { .current },
        benchmarkDate: @escaping () -> Date = { Date() },
        benchmarkMonotonicNanoseconds: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        benchmarkSleep: @escaping (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
        benchmarkUUID: @escaping () -> UUID = { UUID() },
        benchmarkNotice: @escaping (String) -> Void = { _ in },
        daemonLifecycleController: @escaping () -> DaemonLifecycleController = {
            DaemonLifecycleController()
        },
        controlIdentityBootstrap: @escaping (Bool) throws -> Void = { _ in },
        observabilitySink: any HostwrightLogSinking = DisabledHostwrightLogSink(),
        observabilityCorrelationID: @escaping () -> String = { UUID().uuidString.lowercased() },
        observabilityStatus: @escaping () -> HostwrightObservabilityStatus = {
            HostwrightObservabilityStatus(configuration: .disabled)
        },
        eventWatchMonotonicNow: @escaping () -> UInt64 = {
            DispatchTime.now().uptimeNanoseconds
        },
        eventWatchSleep: @escaping (TimeInterval) -> Void = { interval in
            Thread.sleep(forTimeInterval: interval)
        },
        eventWatchCancelled: @escaping () -> Bool = { false },
        metricsDate: @escaping @Sendable () -> Date = Date.init,
        metricsCancelled: @escaping () -> Bool = { false },
        metricsExport: @escaping (
            Data, String, Int, @escaping () -> Bool
        ) throws -> (outputSHA256: String, outputBytes: UInt64) =
            CLIEnvironment.defaultMetricsExport,
        traceDate: @escaping @Sendable () -> Date = Date.init,
        traceCancelled: @escaping () -> Bool = { false },
        supportDate: @escaping @Sendable () -> Date = Date.init,
        supportCancelled: @escaping () -> Bool = { false },
        supportLogs: @escaping @Sendable () -> HostwrightSupportLogCollection = { .unavailable },
        supportEncrypt: @escaping @Sendable (Data, String) throws -> Data = { _, _ in
            throw HostwrightSupportBundleError.encryptionUnavailable
        }
    ) {
        self.fileExists = fileExists
        self.readTextFile = readTextFile
        self.readBoundedTextFile = readBoundedTextFile ?? { path, maximumBytes in
            guard maximumBytes > 0, maximumBytes < Int.max else {
                throw CLITextFileReadError.invalidLimit
            }
            let text = try readTextFile(path)
            guard text.utf8.count <= maximumBytes else {
                return String(repeating: "x", count: maximumBytes + 1)
            }
            return text
        }
        self.readPinnedManifest = readPinnedManifest
        self.writeTextFile = writeTextFile
        self.writeNewTextFile = writeNewTextFile
        self.executablePath = executablePath
        self.localPathResolution = localPathResolution
        self.runtimeAdapter = runtimeAdapter
        self.runtimeAdapterForProvider = runtimeAdapterForProvider ?? { providerID in
            guard providerID == .appleContainerCLI else {
                throw RuntimeProviderSelectionError.providerUnavailable(providerID)
            }
            return runtimeAdapter()
        }
        self.networkProviderForProvider =
            networkProviderForProvider ?? { providerID in
                guard providerID == .appleContainerCLI else {
                    throw RuntimeProviderSelectionError
                        .providerUnavailable(providerID)
                }
                return AppleContainerNetworkAdapter()
            }
        self.runtimeProviderProbes = runtimeProviderProbes ?? {
            do {
                return [
                    .available(try await runtimeAdapter().capabilitySnapshot()),
                    .unavailable(.appleContainerization, reason: .helperHandshakeUnavailable)
                ]
            } catch {
                return [
                    .unavailable(.appleContainerCLI, reason: .probeFailed),
                    .unavailable(.appleContainerization, reason: .helperHandshakeUnavailable)
                ]
            }
        }
        self.secretStore = secretStore
        self.secretResolver = secretResolver ?? {
            hostwrightDefaultSecretResolver(store: secretStore())
        }
        self.secretManager = secretManager
        self.storageProvider = storageProvider ?? {
            throw StorageProviderHelperBootstrapError
                .executableUnavailable
        }
        self.storageProviderRootURL = storageProviderRootURL ?? {
            LocalStorageProvider.defaultRootURL()
        }
        self.readSecretInput = readSecretInput
        self.registryTransport = registryTransport
        self.registryCredentialDocuments = registryCredentialDocuments
        self.registryCredentialHelperResolver = registryCredentialHelperResolver
        self.registryDate = registryDate
        self.imageTrustVerification = imageTrustVerification
        self.swiftVersion = swiftVersion
        self.platformSnapshot = platformSnapshot
        self.operatingSystemDescription = operatingSystemDescription
        self.resourceSnapshot = resourceSnapshot
        self.doctorSystemSnapshot = doctorSystemSnapshot
        self.benchmarkHostSnapshot = benchmarkHostSnapshot
        self.benchmarkDate = benchmarkDate
        self.benchmarkMonotonicNanoseconds = benchmarkMonotonicNanoseconds
        self.benchmarkSleep = benchmarkSleep
        self.benchmarkUUID = benchmarkUUID
        self.benchmarkNotice = benchmarkNotice
        self.daemonLifecycleController = daemonLifecycleController
        self.controlIdentityBootstrap = controlIdentityBootstrap
        self.observabilitySink = observabilitySink
        self.observabilityCorrelationID = observabilityCorrelationID
        self.observabilityStatus = observabilityStatus
        self.eventWatchMonotonicNow = eventWatchMonotonicNow
        self.eventWatchSleep = eventWatchSleep
        self.eventWatchCancelled = eventWatchCancelled
        self.metricsDate = metricsDate
        self.metricsCancelled = metricsCancelled
        self.metricsExport = metricsExport
        self.traceDate = traceDate
        self.traceCancelled = traceCancelled
        self.supportDate = supportDate
        self.supportCancelled = supportCancelled
        self.supportLogs = supportLogs
        self.supportEncrypt = supportEncrypt
    }

    public static func defaultMetricsExport(
        _ data: Data,
        _ path: String,
        _ maximumBytes: Int,
        _ isCancelled: @escaping () -> Bool
    ) throws -> (outputSHA256: String, outputBytes: UInt64) {
        let receipt = try SecureLocalExportWriter.write(
            data,
            to: path,
            maximumBytes: maximumBytes,
            isCancelled: isCancelled,
            unsafeError: HostwrightMetricsError.unsafeExportPath
        )
        return (receipt.outputSHA256, receipt.outputBytes)
    }

    private static let liveContainerizationClient = CLIContainerizationHelperClientLifetime()

    public static let live = CLIEnvironment(
        fileExists: { FileManager.default.fileExists(atPath: $0) },
        readTextFile: { try String(contentsOfFile: $0, encoding: .utf8) },
        readBoundedTextFile: { path, maximumBytes in
            try hostwrightReadBoundedUTF8TextFile(
                path: path,
                maximumBytes: maximumBytes
            )
        },
        readPinnedManifest: { path, maximumBytes, digest in
            try hostwrightReadBoundedUTF8TextFile(path: path, maximumBytes: maximumBytes, expectedSHA256: digest)
        },
        writeTextFile: { path, text in try text.write(toFile: path, atomically: true, encoding: .utf8) },
        writeNewTextFile: { path, text in
            try hostwrightCreateNewTextFile(path: path, text: text)
        },
        executablePath: { ProcessLookup.executablePath(named: $0) },
        localPathResolution: { explicitPath in
            try HostwrightLocalPathResolver.resolve(explicitStateDatabasePath: explicitPath)
        },
        runtimeAdapter: { RuntimeAdapterFactory.defaultLocal() },
        runtimeAdapterForProvider: { providerID in
            if providerID == .appleContainerCLI {
                return AppleContainerCLIAdapter()
            }
            if providerID == .appleContainerization {
                return AppleContainerizationRuntimeAdapter(
                    client: try CLIEnvironment.liveContainerizationClient.client()
                )
            }
            throw RuntimeProviderSelectionError.providerUnavailable(providerID)
        },
        networkProviderForProvider: { providerID in
            if providerID == .appleContainerCLI {
                return AppleContainerNetworkAdapter()
            }
            if providerID == .appleContainerization {
                return try CLIEnvironment.liveContainerizationClient.client()
            }
            throw RuntimeProviderSelectionError
                .providerUnavailable(providerID)
        },
        runtimeProviderProbes: {
            await RuntimeProviderDiscovery.liveProbe()
        },
        secretStore: { UnavailableKeychainSecretStore() },
        secretResolver: {
            hostwrightDefaultSecretResolver(
                store: MacOSKeychainSecretStore()
            )
        },
        secretManager: { StorageProviderKeychainAccess.secretManager() },
        storageProvider: {
            StorageProviderHelperClient(
                configuration:
                    try StorageProviderHelperBootstrapConfiguration
                        .installed()
            )
        },
        storageProviderRootURL: {
            LocalStorageProvider.defaultRootURL()
        },
        readSecretInput: { try HostwrightSecretInputReader.read() },
        swiftVersion: { ProcessLookup.swiftVersionSummary() },
        platformSnapshot: { PlatformSnapshot.current },
        operatingSystemDescription: { ProcessInfo.processInfo.operatingSystemVersionString },
        resourceSnapshot: {
            let platform = PlatformSnapshot.current
            let operatingSystemDescription = ProcessInfo.processInfo.operatingSystemVersionString
            return ResourceIntelligenceSnapshot.current(
                operatingSystemDescription: operatingSystemDescription,
                platform: platform,
                appleContainerExecutablePath: ProcessLookup.executablePath(named: "container")
            )
        },
        doctorSystemSnapshot: {
            DoctorSystemProbe.current(
                executablePath: CommandLine.arguments.first ?? "",
                developmentBuild: HostwrightIdentity.version.contains("-dev"),
                containerExecutablePath: ProcessLookup.executablePath(named: "container"),
                swiftExecutablePath: ProcessLookup.executablePath(named: "swift")
            )
        },
        benchmarkHostSnapshot: { .current },
        benchmarkDate: { Date() },
        benchmarkMonotonicNanoseconds: { DispatchTime.now().uptimeNanoseconds },
        benchmarkSleep: { Thread.sleep(forTimeInterval: $0) },
        benchmarkUUID: { UUID() },
        benchmarkNotice: { message in
            FileHandle.standardError.write(Data((message + "\n").utf8))
        },
        controlIdentityBootstrap: { managedService in
            try HostwrightControlIdentityBootstrap.bootstrapAPIProcesses(managedService: managedService)
        },
        observabilitySink: HostwrightOSLogSink(),
        observabilityStatus: { HostwrightObservabilityStatus(configuration: .live) },
        supportLogs: { SupportBundleOSLogCollector.collect() },
        supportEncrypt: { data, recipient in
            try SupportBundlePlatformEncryptor.encrypt(data, recipientReference: recipient)
        }
    )
}

public extension CLIEnvironment {
    func resolvingRelativePaths(against workingDirectory: String?) throws -> CLIEnvironment {
        guard let workingDirectory else { return self }
        guard workingDirectory.hasPrefix("/"), workingDirectory.utf8.count <= 4_096,
              URL(fileURLWithPath: workingDirectory).standardizedFileURL.path
                == workingDirectory else {
            throw HostwrightLocalPathError.invalidPath(
                role: "Control API working directory",
                path: workingDirectory,
                reason: "the path is not a canonical absolute directory"
            )
        }
        var scoped = self
        let originalFileExists = fileExists
        let originalReadTextFile = readTextFile
        let originalReadBoundedTextFile = readBoundedTextFile
        let originalWriteTextFile = writeTextFile
        let originalWriteNewTextFile = writeNewTextFile
        let originalExecutablePath = executablePath
        let originalLocalPathResolution = localPathResolution
        func resolve(_ path: String) -> String {
            guard !path.hasPrefix("/") else {
                return URL(fileURLWithPath: path).standardizedFileURL.path
            }
            return URL(fileURLWithPath: workingDirectory, isDirectory: true)
                .appendingPathComponent(path).standardizedFileURL.path
        }
        scoped.fileExists = { originalFileExists(resolve($0)) }
        scoped.readTextFile = { try originalReadTextFile(resolve($0)) }
        scoped.readBoundedTextFile = { path, maximumBytes in
            try originalReadBoundedTextFile(resolve(path), maximumBytes)
        }
        if let readPinnedManifest {
            scoped.readPinnedManifest = { path, limit, digest in
                try readPinnedManifest(resolve(path), limit, digest)
            }
        }
        scoped.writeTextFile = { try originalWriteTextFile(resolve($0), $1) }
        scoped.writeNewTextFile = { try originalWriteNewTextFile(resolve($0), $1) }
        scoped.executablePath = { value in
            value.contains("/") ? originalExecutablePath(resolve(value)) : originalExecutablePath(value)
        }
        scoped.localPathResolution = { explicitPath in
            try originalLocalPathResolution(explicitPath.map(resolve))
        }
        return scoped
    }
}

private enum CLITextFileReadError: Error {
    case invalidLimit
    case unsafeFile
    case changedDuringRead
    case readFailed
}

func hostwrightReadBoundedUTF8TextFile(
    path: String,
    maximumBytes: Int,
    expectedSHA256: String? = nil
) throws -> String {
    guard maximumBytes > 0, maximumBytes < Int.max else {
        throw CLITextFileReadError.invalidLimit
    }
    let descriptor = Darwin.open(
        path,
        O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC
    )
    guard descriptor >= 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    defer { _ = Darwin.close(descriptor) }

    var opened = stat()
    guard fstat(descriptor, &opened) == 0,
          opened.st_mode & S_IFMT == S_IFREG,
          opened.st_size >= 0 else {
        throw CLITextFileReadError.unsafeFile
    }

    var data = Data()
    data.reserveCapacity(min(Int(opened.st_size), maximumBytes + 1))
    var buffer = [UInt8](repeating: 0, count: 16 * 1_024)
    while data.count <= maximumBytes {
        let remaining = maximumBytes + 1 - data.count
        let count = Darwin.read(descriptor, &buffer, min(buffer.count, remaining))
        if count < 0, errno == EINTR { continue }
        guard count >= 0 else {
            throw CLITextFileReadError.readFailed
        }
        if count == 0 { break }
        data.append(contentsOf: buffer.prefix(count))
    }
    guard data.count <= maximumBytes else {
        var oversizedFinal = stat()
        guard fstat(descriptor, &oversizedFinal) == 0,
              oversizedFinal.st_mode & S_IFMT == S_IFREG,
              oversizedFinal.st_dev == opened.st_dev,
              oversizedFinal.st_ino == opened.st_ino else {
            throw CLITextFileReadError.changedDuringRead
        }
        if expectedSHA256 != nil {
            throw HostwrightDiagnostic(code: .manifestValidationFailed, message: "Pinned manifest exceeds the byte limit.")
        }
        return String(repeating: "x", count: maximumBytes + 1)
    }

    var final = stat()
    guard fstat(descriptor, &final) == 0,
          final.st_mode & S_IFMT == S_IFREG,
          final.st_dev == opened.st_dev,
          final.st_ino == opened.st_ino,
          final.st_size == opened.st_size,
          final.st_size == data.count,
          final.st_mtimespec.tv_sec == opened.st_mtimespec.tv_sec,
          final.st_mtimespec.tv_nsec == opened.st_mtimespec.tv_nsec,
          final.st_ctimespec.tv_sec == opened.st_ctimespec.tv_sec,
          final.st_ctimespec.tv_nsec == opened.st_ctimespec.tv_nsec else {
        throw CLITextFileReadError.changedDuringRead
    }
    if let expectedSHA256 {
        let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard actual == expectedSHA256 else {
            throw HostwrightDiagnostic(code: .manifestValidationFailed,
                                       message: "Manifest bytes differ from the approved SHA-256.")
        }
    }
    guard let text = String(data: data, encoding: .utf8) else {
        throw ManifestParseError.failed([
            ManifestIssue(
                code: .manifestParseFailed,
                message: "Manifest must be valid UTF-8 text.",
                path: "$"
            )
        ])
    }
    return text
}

@usableFromInline
func hostwrightCreateNewTextFile(path: String, text: String) throws {
    let descriptor = open(
        path,
        O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
        S_IRUSR | S_IWUSR
    )
    guard descriptor >= 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    var completed = false
    defer {
        close(descriptor)
        if !completed {
            unlink(path)
        }
    }

    guard fchmod(descriptor, S_IRUSR | S_IWUSR) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    try HostwrightLocalFilesystemPolicy.validateNoAccessGrantingACL(
        fileDescriptor: descriptor,
        path: path,
        role: "new local output file"
    )
    let data = Data(text.utf8)
    try data.withUnsafeBytes { rawBuffer in
        var offset = 0
        while offset < rawBuffer.count {
            let result = Darwin.write(
                descriptor,
                rawBuffer.baseAddress!.advanced(by: offset),
                rawBuffer.count - offset
            )
            if result < 0, errno == EINTR {
                continue
            }
            guard result > 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            offset += result
        }
    }
    guard fsync(descriptor) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    let parent = (path as NSString).deletingLastPathComponent
    let parentPath = parent.isEmpty ? "." : parent
    let parentDescriptor = open(parentPath, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard parentDescriptor >= 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    defer { close(parentDescriptor) }
    guard fsync(parentDescriptor) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    completed = true
}

final class CLIContainerizationHelperClientLifetime: @unchecked Sendable {
    private let lock = NSLock()
    private let makeClient: @Sendable () throws -> ContainerizationHelperClient
    private var retainedClient: ContainerizationHelperClient?

    init(makeClient: @escaping @Sendable () throws -> ContainerizationHelperClient = {
        ContainerizationHelperClient(configuration: try .installed())
    }) {
        self.makeClient = makeClient
    }

    func client() throws -> ContainerizationHelperClient {
        lock.lock()
        defer { lock.unlock() }
        if let retainedClient { return retainedClient }
        let client = try makeClient()
        retainedClient = client
        return client
    }
}
