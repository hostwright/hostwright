import Foundation
import HostwrightCore
import HostwrightRuntime

public struct OwnershipRecord: Equatable, Sendable {
    public let id: String
    public let resourceIdentifier: String
    public let resourceType: String
    public let projectID: String?
    public let serviceName: String?
    public let runtimeAdapter: String
    public let createdAt: String
    public let observedAt: String
    public let cleanupEligible: Bool
    public let metadataJSONRedacted: String
    public let identityVersion: Int
    public let resourceUUID: String
    public let resourceGeneration: Int
    public let projectResourceUUID: String?
    public let projectGeneration: Int
    public let providerGeneration: Int
    public let fencingToken: String
    public let clusterPlacement: ClusterOwnershipPlacement?

    public init(
        id: String,
        resourceIdentifier: String,
        resourceType: String,
        projectID: String?,
        serviceName: String?,
        runtimeAdapter: String,
        createdAt: String,
        observedAt: String,
        cleanupEligible: Bool,
        metadataJSONRedacted: String,
        identityVersion: Int = 1,
        resourceUUID: String? = nil,
        resourceGeneration: Int = 1,
        projectResourceUUID: String? = nil,
        projectGeneration: Int = 1,
        providerGeneration: Int = 1,
        fencingToken: String? = nil,
        clusterPlacement: ClusterOwnershipPlacement? = nil
    ) {
        self.id = id
        self.resourceIdentifier = resourceIdentifier
        self.resourceType = resourceType
        self.projectID = projectID
        self.serviceName = serviceName
        self.runtimeAdapter = runtimeAdapter
        self.createdAt = createdAt
        self.observedAt = observedAt
        self.cleanupEligible = cleanupEligible
        self.metadataJSONRedacted = metadataJSONRedacted
        self.identityVersion = identityVersion
        self.resourceUUID = resourceUUID ?? HostwrightResourceUUID.legacy(
            kind: "ownership",
            identifier: id
        )
        self.resourceGeneration = resourceGeneration
        self.projectResourceUUID = projectResourceUUID ?? projectID.map {
            HostwrightResourceUUID.legacy(kind: "project", identifier: $0)
        }
        self.projectGeneration = projectGeneration
        self.providerGeneration = providerGeneration
        self.fencingToken = fencingToken ?? HostwrightResourceUUID.legacy(kind: "ownership-fence", identifier: id)
        self.clusterPlacement = clusterPlacement
    }

    public func redacted(using policy: RuntimeRedactionPolicy = .default) -> OwnershipRecord {
        OwnershipRecord(
            id: id,
            resourceIdentifier: resourceIdentifier,
            resourceType: resourceType,
            projectID: projectID,
            serviceName: serviceName,
            runtimeAdapter: runtimeAdapter,
            createdAt: createdAt,
            observedAt: observedAt,
            cleanupEligible: cleanupEligible,
            metadataJSONRedacted: StateJSON.redactedJSONPreservingInvalid(
                metadataJSONRedacted,
                using: policy
            ),
            identityVersion: identityVersion,
            resourceUUID: resourceUUID,
            resourceGeneration: resourceGeneration,
            projectResourceUUID: projectResourceUUID,
            projectGeneration: projectGeneration,
            providerGeneration: providerGeneration,
            fencingToken: fencingToken,
            clusterPlacement: clusterPlacement
        )
    }
}

extension OwnershipRepository {
    static func insert(_ redacted: OwnershipRecord, on connection: SQLiteConnection) throws {
        try connection.run(
            """
            INSERT INTO ownership_records (
                id, resource_identifier, resource_type, project_id, service_name, runtime_adapter,
                created_at, observed_at, cleanup_eligible, metadata_json_redacted, identity_version,
                resource_uuid, resource_generation, project_resource_uuid, project_generation,
                provider_generation, fencing_token
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            bindings: [
                .text(redacted.id),
                .text(redacted.resourceIdentifier),
                .text(redacted.resourceType),
                optionalText(redacted.projectID),
                optionalText(redacted.serviceName),
                .text(redacted.runtimeAdapter),
                .text(redacted.createdAt),
                .text(redacted.observedAt),
                .bool(redacted.cleanupEligible),
                .text(redacted.metadataJSONRedacted),
                .int(redacted.identityVersion),
                .text(redacted.resourceUUID),
                .int(redacted.resourceGeneration),
                optionalText(redacted.projectResourceUUID),
                .int(redacted.projectGeneration),
                .int(redacted.providerGeneration),
                .text(redacted.fencingToken)
            ]
        )
    }
}
