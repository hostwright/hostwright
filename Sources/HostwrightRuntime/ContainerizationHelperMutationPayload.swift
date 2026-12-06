public struct ContainerizationHelperMutationPayload: Codable, Equatable, Sendable {
    public let resourceIdentifier: String
    public let resourceUUID: String
    public let expectedOwnership: RuntimeInventoryOwnershipEvidence?
    public let expectedExitedInstance: RuntimeExitedInstance?

    public init(resourceIdentifier: String, resourceUUID: String,
                expectedOwnership: RuntimeInventoryOwnershipEvidence? = nil, expectedExitedInstance: RuntimeExitedInstance? = nil) {
        self.resourceIdentifier = resourceIdentifier
        self.resourceUUID = resourceUUID
        self.expectedOwnership = expectedOwnership
        self.expectedExitedInstance = expectedExitedInstance
    }
}

public struct ContainerizationHelperMutationResult: Codable, Equatable, Sendable {
    public let resourceIdentifier: String
    public let lifecycle: RuntimeInventoryLifecycleState
    public let verified: Bool

    public init(
        resourceIdentifier: String,
        lifecycle: RuntimeInventoryLifecycleState,
        verified: Bool
    ) {
        self.resourceIdentifier = resourceIdentifier
        self.lifecycle = lifecycle
        self.verified = verified
    }
}
