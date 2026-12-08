import Containerization
import Foundation
import HostwrightNetworking
import HostwrightRuntime

struct ContainerizationHelperResolvedProcess: Equatable, Sendable {
    let command: [String]
    let environment: [RuntimeInventoryEnvironmentEntry]
    let workingDirectory: String
    let user: String?
}

struct ContainerizationHelperImageRecord: Equatable, Sendable {
    let evidence: ContainerizationHelperImageEvidence
    let references: [String]
}

struct ContainerizationHelperRuntimeNetworkRecord: Equatable, Sendable {
    let identity: RuntimeNetworkIdentity
    let mode: RuntimeNetworkMode
    let ipv4Subnet: String
    let ipv4Gateway: String
    let ipv6Prefix: String?
    let ipv6Gateway: String?
    let labels: [String: String]

    func inventory() throws -> RuntimeInventoryNetwork {
        let ownership = try RuntimeManagedResourceIdentity.ownershipEvidence(
            from: labels,
            expectedProviderID: .appleContainerization
        )
        guard ownership != nil else {
            throw ContainerizationHelperBackendError.executionFailed(
                "managed network ownership evidence is missing"
            )
        }
        return RuntimeInventoryNetwork(
            runtimeID: identity.runtimeIdentifier,
            name: identity.runtimeIdentifier,
            kind: "vmnet:\(mode.rawValue)",
            addresses: [ipv4Subnet, ipv4Gateway] +
                [ipv6Prefix, ipv6Gateway].compactMap { $0 },
            labels: labels.map {
                RuntimeInventoryLabel(key: $0.key, value: $0.value)
            }.sorted {
                ($0.key, $0.value) < ($1.key, $1.value)
            },
            ownership: ownership
        )
    }
}

struct ContainerizationGuestNetworkPolicyEvidence:
    Equatable,
    Sendable
{
    let generation: Int
    let sha256: String
    let verified: Bool
}

protocol ContainerizationHelperRuntimeDriving: Sendable {
    func resolveProcess(
        for request: ContainerizationHelperCreatePayload
    ) async throws -> ContainerizationHelperResolvedProcess
    func localImageEvidence(reference: String) async throws -> ContainerizationHelperImageEvidence
    func listImages() async throws -> [ContainerizationHelperImageRecord]
    func listNetworks() async throws -> [ContainerizationHelperRuntimeNetworkRecord]
    func inspectNetwork(
        _ identity: RuntimeNetworkIdentity
    ) async throws -> ContainerizationHelperRuntimeNetworkRecord?
    func createNetwork(
        _ request: RuntimeNetworkCreateRequest,
        labels: [String: String]
    ) async throws -> ContainerizationHelperRuntimeNetworkRecord
    func deleteNetwork(_ identity: RuntimeNetworkIdentity) async throws
    func networkAttachments(
        resourceIdentifier: String
    ) async throws -> [RuntimeInventoryNetworkAttachment]
    func networkPolicyCapabilities()
        async -> RuntimeNetworkPolicyProviderCapabilities
    func reconcileNetworkPolicies(
        records: [ContainerizationHelperPersistedRecord]
    ) async throws -> [String: ContainerizationGuestNetworkPolicyEvidence]
    func create(
        _ record: ContainerizationHelperPersistedRecord,
        networks: [RuntimeDesiredNetworkAttachment]
    ) async throws
    func start(_ record: ContainerizationHelperPersistedRecord) async throws
    func observeInitExit(_ record: ContainerizationHelperPersistedRecord) async throws -> Int32?
    func waitForInitExit(_ record: ContainerizationHelperPersistedRecord, timeoutSeconds: Int64) async throws -> Int32
    func probeExec(_ record: ContainerizationHelperPersistedRecord, arguments: [String], timeoutSeconds: Int64) async throws -> Int32
    func restart(_ record: ContainerizationHelperPersistedRecord) async throws
    func stop(_ record: ContainerizationHelperPersistedRecord) async throws
    func stopTracked(_ record: ContainerizationHelperPersistedRecord) async throws
    func delete(_ record: ContainerizationHelperPersistedRecord) async throws
    func allocation(resourceIdentifier: String) async throws -> RuntimeInventoryAllocation?
    func usage(resourceIdentifier: String) async throws -> ContainerizationHelperResourceUsage
    func shutdown() async
    func shutdownIfIdle() async -> Bool
}

extension ContainerizationHelperRuntimeDriving {
    func probeExec(_ record: ContainerizationHelperPersistedRecord, arguments: [String], timeoutSeconds: Int64) async throws -> Int32 {
        throw ContainerizationHelperBackendError.unavailable("The runtime cannot execute workload probes.")
    }

    func stopTracked(_ record: ContainerizationHelperPersistedRecord) async throws {
        throw ContainerizationHelperBackendError.unavailable("Exact native stop is unavailable.")
    }

    func shutdownIfIdle() async -> Bool { false }
    func observeInitExit(_ record: ContainerizationHelperPersistedRecord) async throws -> Int32? { nil }
    func waitForInitExit(_ record: ContainerizationHelperPersistedRecord, timeoutSeconds: Int64) async throws -> Int32 {
        throw ContainerizationHelperBackendError.unavailable("Bounded native exit observation is unavailable.")
    }

    func networkPolicyCapabilities()
        async -> RuntimeNetworkPolicyProviderCapabilities {
        .unavailable
    }

    func reconcileNetworkPolicies(
        records: [ContainerizationHelperPersistedRecord]
    ) async throws -> [String: ContainerizationGuestNetworkPolicyEvidence] {
        [:]
    }
}

enum ContainerizationHelperSDKResourceConfiguration {
    static func make(cpuCount: Int?, memoryBytes: UInt64?) throws -> LinuxContainer.Configuration {
        guard let cpuCount, let memoryBytes,
              ContainerizationHelperResourceAllocation.isValid(cpuCount: cpuCount, memoryBytes: memoryBytes) else {
            throw ContainerizationHelperBackendError.rejected("stored allocation is missing or invalid")
        }
        var configuration = LinuxContainer.Configuration()
        configuration.cpus = cpuCount
        configuration.memoryInBytes = memoryBytes
        return configuration
    }
}
