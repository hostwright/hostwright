import Foundation
import HostwrightCore

public struct RuntimeMutationContext: Equatable, Sendable {
    public let providerAPIVersion: Int
    public let providerID: RuntimeProviderID
    public let capabilitySHA256: String
    public let operationID: String
    public let resourceUUID: String
    public let resourceGeneration: Int
    public let projectResourceUUID: String
    public let projectGeneration: Int
    public let providerGeneration: Int
    public let fencingToken: String
    // The provider checks this before sending the unchanged helper wire context.
    public let clusterNodeUUID: UUID?

    public init(
        providerAPIVersion: Int = HostwrightContractVersions.runtimeProviderAPI,
        providerID: RuntimeProviderID,
        capabilitySHA256: String,
        operationID: String,
        resourceUUID: String,
        resourceGeneration: Int,
        projectResourceUUID: String,
        projectGeneration: Int,
        providerGeneration: Int,
        fencingToken: String,
        clusterNodeUUID: UUID? = nil
    ) {
        self.providerAPIVersion = providerAPIVersion
        self.providerID = providerID
        self.capabilitySHA256 = capabilitySHA256
        self.operationID = operationID
        self.resourceUUID = resourceUUID
        self.resourceGeneration = resourceGeneration
        self.projectResourceUUID = projectResourceUUID
        self.projectGeneration = projectGeneration
        self.providerGeneration = providerGeneration
        self.fencingToken = fencingToken
        self.clusterNodeUUID = clusterNodeUUID
    }

    public var validationIssue: String? {
        guard providerAPIVersion == HostwrightContractVersions.runtimeProviderAPI else {
            return "Mutation context provider API version is unsupported."
        }
        guard RuntimeProviderID.knownValues.contains(providerID) else {
            return "Mutation context provider identity is unsupported."
        }
        guard capabilitySHA256.range(
            of: "^[a-f0-9]{64}$",
            options: .regularExpression
        ) != nil else {
            return "Mutation context capability digest must be a lowercase SHA-256 value."
        }
        guard !operationID.isEmpty,
              operationID.count <= 256,
              operationID.rangeOfCharacter(from: .controlCharacters) == nil else {
            return "Mutation context operation identity is invalid."
        }
        guard HostwrightResourceUUID.isValid(resourceUUID),
              HostwrightResourceUUID.isValid(projectResourceUUID),
              HostwrightResourceUUID.isValid(fencingToken) else {
            return "Mutation context resource, project, and fencing identities must be UUIDs."
        }
        guard resourceGeneration > 0,
              projectGeneration > 0,
              providerGeneration > 0 else {
            return "Mutation context generations must be positive."
        }
        return nil
    }
}
