import Foundation
import HostwrightCore

public struct RuntimeInventoryInitExit: Codable, Equatable, Hashable, Sendable {
    public let operationID: String
    public let exitCode: Int32

    public init(operationID: String, exitCode: Int32) {
        self.operationID = operationID
        self.exitCode = exitCode
    }

    package var isValid: Bool {
        Self.isValidOperationID(operationID) && operationID.utf8.count <= RuntimeInventoryLimits.maximumStringBytes
    }

    package static func isValidOperationID(_ value: String) -> Bool {
        (1...256).contains(value.count) && value.rangeOfCharacter(from: .controlCharacters) == nil
    }
}

public struct RuntimeExitedInstance: Codable, Equatable, Hashable, Sendable {
    public let runtimeInstanceID: String
    public let initExit: RuntimeInventoryInitExit

    public init(runtimeInstanceID: String, initExit: RuntimeInventoryInitExit) {
        self.runtimeInstanceID = runtimeInstanceID
        self.initExit = initExit
    }

    package var isValid: Bool { HostwrightResourceUUID.isValid(runtimeInstanceID) && initExit.isValid }

    package func restartSuccessorID(resourceUUID: String, operationID: String) -> String? {
        guard isValid, let predecessor = UUID(uuidString: runtimeInstanceID), let resource = UUID(uuidString: resourceUUID),
              RuntimeInventoryInitExit.isValidOperationID(operationID) else { return nil }
        let oldID = predecessor.uuidString.lowercased()
        let successor = HostwrightResourceUUID.legacy(
            kind: "exited-restart-instance", identifier: "\(oldID):\(resource.uuidString.lowercased()):\(operationID)"
        )
        return successor == oldID ? nil : successor
    }
}

public struct RuntimeStopWitness: Codable, Equatable, Sendable {
    public let runtimeInstanceID: String
    public let sourceFencingToken: String

    public init(runtimeInstanceID: String, sourceFencingToken: String) {
        self.runtimeInstanceID = runtimeInstanceID
        self.sourceFencingToken = sourceFencingToken
    }

    package var isValid: Bool {
        [runtimeInstanceID, sourceFencingToken].allSatisfy {
            UUID(uuidString: $0)?.uuidString.lowercased() == $0
        }
    }
}

public struct RuntimeContainerTimestamps: Codable, Equatable, Hashable, Sendable {
    public let createdAt: String
    public let startedAt: String?

    public init?(createdAt: String, startedAt: String? = nil) {
        guard let created = Self.parse(createdAt) else { return nil }
        if let startedAt {
            guard let started = Self.parse(startedAt), started >= created else { return nil }
        }
        self.createdAt = createdAt
        self.startedAt = startedAt
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let created = try values.decode(String.self, forKey: .createdAt)
        let started = try values.decodeIfPresent(String.self, forKey: .startedAt)
        guard let evidence = Self(createdAt: created, startedAt: started) else {
            throw DecodingError.dataCorruptedError(forKey: .createdAt, in: values, debugDescription: "Invalid container timestamps.")
        }
        self = evidence
    }

    private static func parse(_ value: String) -> Date? {
        guard value.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,9})?(Z|[+-][0-9]{2}:[0-9]{2})/) != nil else {
            return nil
        }
        return try? Date.ISO8601FormatStyle(includingFractionalSeconds: value.contains(".")).parse(value)
    }
}

public struct RuntimeInventoryContainer: Codable, Equatable, Hashable, Sendable {
    public let runtimeID: String
    public let name: String
    public let imageID: String?
    public let imageReference: String
    public let lifecycle: RuntimeInventoryLifecycleState
    public let health: RuntimeInventoryHealth
    public let labels: [RuntimeInventoryLabel]
    public let ownership: RuntimeInventoryOwnershipEvidence?
    public let initExit: RuntimeInventoryInitExit?
    public let timestamps: RuntimeContainerTimestamps?
    public let initConfiguration: RuntimeInventoryInitConfiguration
    public let ports: [RuntimeInventoryPort]
    public let publishedSockets: [RuntimeUnixSocketPublication]
    public let mounts: [RuntimeInventoryMount]
    public let networks: [RuntimeInventoryNetworkAttachment]
    public let allocation: RuntimeInventoryAllocation?
    public let usage: RuntimeInventoryUsage?
    public let services: [RuntimeInventoryService]

    private enum CodingKeys: String, CodingKey {
        case runtimeID
        case name
        case imageID
        case imageReference
        case lifecycle
        case health
        case labels
        case ownership
        case initExit
        case timestamps
        case initConfiguration
        case ports
        case publishedSockets
        case mounts
        case networks
        case allocation
        case usage
        case services
    }

    public init(
        runtimeID: String,
        name: String,
        imageID: String? = nil,
        imageReference: String,
        lifecycle: RuntimeInventoryLifecycleState,
        health: RuntimeInventoryHealth,
        labels: [RuntimeInventoryLabel],
        ownership: RuntimeInventoryOwnershipEvidence? = nil,
        initExit: RuntimeInventoryInitExit? = nil,
        timestamps: RuntimeContainerTimestamps? = nil,
        initConfiguration: RuntimeInventoryInitConfiguration,
        ports: [RuntimeInventoryPort],
        publishedSockets: [RuntimeUnixSocketPublication] = [],
        mounts: [RuntimeInventoryMount],
        networks: [RuntimeInventoryNetworkAttachment],
        allocation: RuntimeInventoryAllocation? = nil,
        usage: RuntimeInventoryUsage? = nil,
        services: [RuntimeInventoryService]
    ) {
        self.runtimeID = runtimeID
        self.name = name
        self.imageID = imageID
        self.imageReference = imageReference
        self.lifecycle = lifecycle
        self.health = health
        self.labels = labels
        self.ownership = ownership
        self.initExit = initExit
        self.timestamps = timestamps
        self.initConfiguration = initConfiguration
        self.ports = ports
        self.publishedSockets = publishedSockets
        self.mounts = mounts
        self.networks = networks
        self.allocation = allocation
        self.usage = usage
        self.services = services
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        runtimeID = try values.decode(String.self, forKey: .runtimeID)
        name = try values.decode(String.self, forKey: .name)
        imageID = try values.decodeIfPresent(String.self, forKey: .imageID)
        imageReference = try values.decode(String.self, forKey: .imageReference)
        lifecycle = try values.decode(RuntimeInventoryLifecycleState.self, forKey: .lifecycle)
        health = try values.decode(RuntimeInventoryHealth.self, forKey: .health)
        labels = try values.decode([RuntimeInventoryLabel].self, forKey: .labels)
        ownership = try values.decodeIfPresent(
            RuntimeInventoryOwnershipEvidence.self,
            forKey: .ownership
        )
        initExit = try values.decodeIfPresent(RuntimeInventoryInitExit.self, forKey: .initExit)
        timestamps = try values.decodeIfPresent(RuntimeContainerTimestamps.self, forKey: .timestamps)
        initConfiguration = try values.decode(
            RuntimeInventoryInitConfiguration.self,
            forKey: .initConfiguration
        )
        ports = try values.decode([RuntimeInventoryPort].self, forKey: .ports)
        publishedSockets = try values.decodeIfPresent(
            [RuntimeUnixSocketPublication].self,
            forKey: .publishedSockets
        ) ?? []
        mounts = try values.decode([RuntimeInventoryMount].self, forKey: .mounts)
        networks = try values.decode([RuntimeInventoryNetworkAttachment].self, forKey: .networks)
        allocation = try values.decodeIfPresent(RuntimeInventoryAllocation.self, forKey: .allocation)
        usage = try values.decodeIfPresent(RuntimeInventoryUsage.self, forKey: .usage)
        services = try values.decode([RuntimeInventoryService].self, forKey: .services)
    }
}
