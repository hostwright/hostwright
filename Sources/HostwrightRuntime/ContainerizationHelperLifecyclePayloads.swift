import Foundation
import HostwrightCore
import HostwrightNetworking

public enum ContainerizationHelperResourceAllocation {
    public static func isValid(cpuCount: Int?, memoryBytes: UInt64?) -> Bool {
        guard let cpuCount, let memoryBytes else { return false }
        // The SDK converts CPU quota and memory limits to signed cgroup values.
        return cpuCount > 0 && cpuCount <= Int.max / 100_000 &&
            memoryBytes > 0 && memoryBytes <= UInt64(Int64.max)
    }
}

public struct ContainerizationHelperCreatePayload: Codable, Equatable, Sendable {
    public let resourceIdentifier: String
    public let resourceUUID: String
    public let projectUUID: String
    public let logicalServiceName: String
    public let image: ContainerizationHelperImageEvidence
    public let command: [String]
    public let environment: [RuntimeInventoryEnvironmentEntry]
    public let labels: [RuntimeInventoryLabel]
    public let volumeMounts: [RuntimeInventoryMount]
    public let networks: [RuntimeDesiredNetworkAttachment]
    public let cpuCount: Int?
    public let memoryBytes: UInt64?
    public let runDispatchDeadlineMilliseconds: Int64?
    public let networkPolicy: HostwrightServiceNetworkPolicy?

    public init(
        resourceIdentifier: String,
        resourceUUID: String,
        projectUUID: String,
        logicalServiceName: String = "service",
        image: ContainerizationHelperImageEvidence,
        command: [String],
        environment: [RuntimeInventoryEnvironmentEntry],
        labels: [RuntimeInventoryLabel],
        volumeMounts: [RuntimeInventoryMount] = [],
        networks: [RuntimeDesiredNetworkAttachment] = [],
        cpuCount: Int? = nil,
        memoryBytes: UInt64? = nil,
        networkPolicy: HostwrightServiceNetworkPolicy? = nil,
        runDispatchDeadlineMilliseconds: Int64? = nil
    ) {
        self.resourceIdentifier = resourceIdentifier
        self.resourceUUID = resourceUUID
        self.projectUUID = projectUUID
        self.logicalServiceName = logicalServiceName
        self.image = image
        self.command = command
        self.environment = environment
        self.labels = labels
        self.volumeMounts = volumeMounts
        self.networks = networks
        self.cpuCount = cpuCount
        self.memoryBytes = memoryBytes
        self.networkPolicy = networkPolicy
        self.runDispatchDeadlineMilliseconds = runDispatchDeadlineMilliseconds
    }

    private enum CodingKeys: String, CodingKey {
        case resourceIdentifier
        case resourceUUID
        case projectUUID
        case logicalServiceName
        case image
        case command
        case environment
        case labels
        case volumeMounts
        case networks
        case cpuCount
        case memoryBytes
        case networkPolicy
        case runDispatchDeadlineMilliseconds
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            resourceIdentifier: try values.decode(String.self, forKey: .resourceIdentifier),
            resourceUUID: try values.decode(String.self, forKey: .resourceUUID),
            projectUUID: try values.decode(String.self, forKey: .projectUUID),
            logicalServiceName:
                try values.decodeIfPresent(
                    String.self,
                    forKey: .logicalServiceName
                ) ??
                values.decode(
                    [RuntimeInventoryLabel].self,
                    forKey: .labels
                ).first {
                    $0.key == RuntimeManagedResourceIdentity.serviceLabel
                }?.value ??
                "service",
            image: try values.decode(ContainerizationHelperImageEvidence.self, forKey: .image),
            command: try values.decode([String].self, forKey: .command),
            environment: try values.decode(
                [RuntimeInventoryEnvironmentEntry].self,
                forKey: .environment
            ),
            labels: try values.decode([RuntimeInventoryLabel].self, forKey: .labels),
            volumeMounts: try values.decodeIfPresent([RuntimeInventoryMount].self, forKey: .volumeMounts) ?? [],
            networks: try values.decodeIfPresent(
                [RuntimeDesiredNetworkAttachment].self,
                forKey: .networks
            ) ?? [],
            cpuCount: try values.decodeIfPresent(Int.self, forKey: .cpuCount),
            memoryBytes: try values.decodeIfPresent(UInt64.self, forKey: .memoryBytes),
            networkPolicy: try values.decodeIfPresent(
                HostwrightServiceNetworkPolicy.self,
                forKey: .networkPolicy
            ),
            runDispatchDeadlineMilliseconds: try values.decodeIfPresent(Int64.self, forKey: .runDispatchDeadlineMilliseconds)
        )
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(resourceIdentifier, forKey: .resourceIdentifier)
        try values.encode(resourceUUID, forKey: .resourceUUID)
        try values.encode(projectUUID, forKey: .projectUUID)
        try values.encode(logicalServiceName, forKey: .logicalServiceName)
        try values.encode(image, forKey: .image)
        try values.encode(command, forKey: .command)
        try values.encode(environment, forKey: .environment)
        try values.encode(labels, forKey: .labels)
        try values.encodeIfPresent(cpuCount, forKey: .cpuCount)
        try values.encodeIfPresent(memoryBytes, forKey: .memoryBytes)
        if !volumeMounts.isEmpty { try values.encode(volumeMounts, forKey: .volumeMounts) }
        if !networks.isEmpty {
            try values.encode(networks, forKey: .networks)
        }
        try values.encodeIfPresent(networkPolicy, forKey: .networkPolicy)
        try values.encodeIfPresent(runDispatchDeadlineMilliseconds, forKey: .runDispatchDeadlineMilliseconds)
    }
}

public struct ContainerizationHelperRunCreateObservation: Codable, Equatable, Sendable {
    public let resourceIdentifier: String
    public let dispatchDeadlineMilliseconds: Int64

    public init(resourceIdentifier: String, dispatchDeadlineMilliseconds: Int64) {
        self.resourceIdentifier = resourceIdentifier
        self.dispatchDeadlineMilliseconds = dispatchDeadlineMilliseconds
    }
}

public struct ContainerizationHelperInstancePayload: Codable, Equatable, Sendable {
    public let resourceIdentifier: String
    public let runtimeInstanceUUID: UUID
    public let expectedOwnership: RuntimeInventoryOwnershipEvidence

    public init(resourceIdentifier: String, runtimeInstanceUUID: UUID, expectedOwnership: RuntimeInventoryOwnershipEvidence) {
        self.resourceIdentifier = resourceIdentifier
        self.runtimeInstanceUUID = runtimeInstanceUUID
        self.expectedOwnership = expectedOwnership
    }

    package func requireMatching(_ context: RuntimeMutationContext) throws {
        let owner = expectedOwnership
        guard context.validationIssue == nil, context.providerID == .appleContainerization,
              owner.providerID == context.providerID, owner.resourceUUID == context.resourceUUID,
              owner.resourceGeneration == context.resourceGeneration, owner.projectUUID == context.projectResourceUUID,
              owner.projectGeneration == context.projectGeneration, owner.providerGeneration == context.providerGeneration,
              owner.fencingToken == context.fencingToken, runtimeInstanceUUID != UUID(uuidString: context.resourceUUID) else {
            throw ContainerizationHelperServiceError.invalidPayload
        }
    }
}
