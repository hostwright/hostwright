import Foundation
import HostwrightCore
import HostwrightRuntime
import HostwrightState

public struct LifecyclePlanNode: Codable, Equatable, Sendable {
    public let key: String
    public let action: LifecyclePlanAction
    public let serviceName: String?
    public let resourceIdentifier: String?
    public let resourceUUID: String
    public let resourceGeneration: Int
    public let fencingToken: String
    public let dependencies: [String]
    public let preconditions: [LifecyclePlanCondition]
    public let postconditions: [LifecyclePlanCondition]
    public let timeoutSeconds: Int
    public let compensation: LifecycleCompensation?
    public let desiredSpecificationJSONRedacted: String
    public let clusterPlacement: ClusterOwnershipPlacement?
    public let idempotencyKey: String

    package var requiresVerifiedCompletion: Bool {
        action == .start && postconditions.contains { $0.kind == "lifecycle" && $0.expectedValue == RuntimeLifecycleState.exited.rawValue }
    }

    package func matchesDesiredSpecification(_ json: String) throws -> Bool {
        desiredSpecificationJSONRedacted == (try LifecycleCanonicalJSON.canonicalObjectJSON(json))
    }

    private enum CodingKeys: String, CodingKey {
        case key
        case action
        case serviceName
        case resourceIdentifier
        case resourceUUID
        case resourceGeneration
        case fencingToken
        case dependencies
        case preconditions
        case postconditions
        case timeoutSeconds
        case compensation
        case desiredSpecificationJSONRedacted
        case clusterPlacement
        case idempotencyKey
    }

    public init(
        key: String,
        action: LifecyclePlanAction,
        serviceName: String? = nil,
        resourceIdentifier: String? = nil,
        resourceUUID: String,
        resourceGeneration: Int,
        fencingToken: String,
        dependencies: [String] = [],
        preconditions: [LifecyclePlanCondition] = [],
        postconditions: [LifecyclePlanCondition] = [],
        timeoutSeconds: Int = 30,
        compensation: LifecycleCompensation? = nil,
        desiredSpecificationJSONRedacted: String = "{}",
        clusterPlacement: ClusterOwnershipPlacement? = nil
    ) throws {
        let normalizedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isStableIdentifier(normalizedKey) else {
            throw LifecyclePlanError.invalidField("Lifecycle node key must be a stable identifier.")
        }
        guard Self.isStableIdentifier(action.rawValue) else {
            throw LifecyclePlanError.invalidField("Lifecycle node action must be a stable identifier.")
        }
        guard HostwrightResourceUUID.isValid(resourceUUID),
              HostwrightResourceUUID.isValid(fencingToken),
              resourceGeneration > 0,
              (1...RuntimeCommandTimeout.maximumSeconds).contains(timeoutSeconds) else {
            throw LifecyclePlanError.invalidField(
                "Lifecycle node identity, generation, fence, or timeout is invalid."
            )
        }
        if let compensation {
            guard Self.isStableIdentifier(compensation.action.rawValue),
                  (1...RuntimeCommandTimeout.maximumSeconds).contains(compensation.timeoutSeconds) else {
                throw LifecyclePlanError.invalidField("Lifecycle compensation is invalid.")
            }
        }
        let normalizedDependencies = dependencies.sorted()
        guard Set(normalizedDependencies).count == normalizedDependencies.count,
              !normalizedDependencies.contains(normalizedKey),
              normalizedDependencies.allSatisfy(Self.isStableIdentifier) else {
            throw LifecyclePlanError.invalidField(
                "Lifecycle node dependencies must be unique stable identifiers and cannot reference self."
            )
        }
        let canonicalDesiredSpecification = try LifecycleCanonicalJSON.canonicalObjectJSON(
            desiredSpecificationJSONRedacted
        )

        self.key = normalizedKey
        self.action = action
        self.serviceName = serviceName
        self.resourceIdentifier = resourceIdentifier
        self.resourceUUID = resourceUUID.lowercased()
        self.resourceGeneration = resourceGeneration
        self.fencingToken = fencingToken.lowercased()
        self.dependencies = normalizedDependencies
        self.preconditions = preconditions.sorted { $0.orderingKey < $1.orderingKey }
        self.postconditions = postconditions.sorted { $0.orderingKey < $1.orderingKey }
        self.timeoutSeconds = timeoutSeconds
        self.compensation = compensation
        self.desiredSpecificationJSONRedacted = canonicalDesiredSpecification
        self.clusterPlacement = clusterPlacement
        self.idempotencyKey = try Self.makeIdempotencyKey(
            key: normalizedKey,
            action: action,
            serviceName: serviceName,
            resourceIdentifier: resourceIdentifier,
            resourceUUID: resourceUUID.lowercased(),
            resourceGeneration: resourceGeneration,
            fencingToken: fencingToken.lowercased(),
            dependencies: normalizedDependencies,
            preconditions: self.preconditions,
            postconditions: self.postconditions,
            timeoutSeconds: timeoutSeconds,
            compensation: compensation,
            desiredSpecificationJSONRedacted: canonicalDesiredSpecification,
            clusterPlacement: clusterPlacement
        )
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let persistedIdempotencyKey = try values.decode(String.self, forKey: .idempotencyKey)
        let canonical: LifecyclePlanNode
        do {
            canonical = try LifecyclePlanNode(
                key: values.decode(String.self, forKey: .key),
                action: values.decode(LifecyclePlanAction.self, forKey: .action),
                serviceName: values.decodeIfPresent(String.self, forKey: .serviceName),
                resourceIdentifier: values.decodeIfPresent(
                    String.self,
                    forKey: .resourceIdentifier
                ),
                resourceUUID: values.decode(String.self, forKey: .resourceUUID),
                resourceGeneration: values.decode(Int.self, forKey: .resourceGeneration),
                fencingToken: values.decode(String.self, forKey: .fencingToken),
                dependencies: values.decode([String].self, forKey: .dependencies),
                preconditions: values.decode(
                    [LifecyclePlanCondition].self,
                    forKey: .preconditions
                ),
                postconditions: values.decode(
                    [LifecyclePlanCondition].self,
                    forKey: .postconditions
                ),
                timeoutSeconds: values.decode(Int.self, forKey: .timeoutSeconds),
                compensation: values.decodeIfPresent(
                    LifecycleCompensation.self,
                    forKey: .compensation
                ),
                desiredSpecificationJSONRedacted: values.decode(
                    String.self,
                    forKey: .desiredSpecificationJSONRedacted
                ),
                clusterPlacement: values.decodeIfPresent(ClusterOwnershipPlacement.self, forKey: .clusterPlacement)
            )
        } catch {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Lifecycle plan node failed canonical validation.",
                    underlyingError: error
                )
            )
        }
        guard canonical.idempotencyKey == persistedIdempotencyKey else {
            throw DecodingError.dataCorruptedError(
                forKey: .idempotencyKey,
                in: values,
                debugDescription: "Lifecycle node idempotency key does not match its canonical fields."
            )
        }
        self = canonical
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(key, forKey: .key)
        try values.encode(action, forKey: .action)
        try values.encodeIfPresent(serviceName, forKey: .serviceName)
        try values.encodeIfPresent(resourceIdentifier, forKey: .resourceIdentifier)
        try values.encode(resourceUUID, forKey: .resourceUUID)
        try values.encode(resourceGeneration, forKey: .resourceGeneration)
        try values.encode(fencingToken, forKey: .fencingToken)
        try values.encode(dependencies, forKey: .dependencies)
        try values.encode(preconditions, forKey: .preconditions)
        try values.encode(postconditions, forKey: .postconditions)
        try values.encode(timeoutSeconds, forKey: .timeoutSeconds)
        try values.encodeIfPresent(compensation, forKey: .compensation)
        try values.encode(
            desiredSpecificationJSONRedacted,
            forKey: .desiredSpecificationJSONRedacted
        )
        try values.encode(idempotencyKey, forKey: .idempotencyKey)
        try values.encodeIfPresent(clusterPlacement, forKey: .clusterPlacement)
    }

    private static func makeIdempotencyKey(
        key: String,
        action: LifecyclePlanAction,
        serviceName: String?,
        resourceIdentifier: String?,
        resourceUUID: String,
        resourceGeneration: Int,
        fencingToken: String,
        dependencies: [String],
        preconditions: [LifecyclePlanCondition],
        postconditions: [LifecyclePlanCondition],
        timeoutSeconds: Int,
        compensation: LifecycleCompensation?,
        desiredSpecificationJSONRedacted: String,
        clusterPlacement: ClusterOwnershipPlacement?
    ) throws -> String {
        struct Identity: Encodable {
            let key: String
            let action: LifecyclePlanAction
            let serviceName: String?
            let resourceIdentifier: String?
            let resourceUUID: String
            let resourceGeneration: Int
            let fencingToken: String
            let dependencies: [String]
            let preconditions: [LifecyclePlanCondition]
            let postconditions: [LifecyclePlanCondition]
            let timeoutSeconds: Int
            let compensation: LifecycleCompensation?
            let desiredSpecificationJSONRedacted: String
            let clusterPlacement: ClusterOwnershipPlacement?
        }
        let data = try LifecycleCanonicalJSON.encode(
            Identity(
                key: key,
                action: action,
                serviceName: serviceName,
                resourceIdentifier: resourceIdentifier,
                resourceUUID: resourceUUID,
                resourceGeneration: resourceGeneration,
                fencingToken: fencingToken,
                dependencies: dependencies,
                preconditions: preconditions,
                postconditions: postconditions,
                timeoutSeconds: timeoutSeconds,
                compensation: compensation,
                desiredSpecificationJSONRedacted: desiredSpecificationJSONRedacted,
                clusterPlacement: clusterPlacement
            )
        )
        return "lifecycle-node:\(LifecycleCanonicalJSON.sha256(data))"
    }

    private static func isStableIdentifier(_ value: String) -> Bool {
        value.range(
            of: #"^[a-z0-9](?:[a-z0-9._-]{0,126}[a-z0-9])?$"#,
            options: .regularExpression
        ) != nil
    }
}
