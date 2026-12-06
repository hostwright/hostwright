import HostwrightCore

public struct ContainerizationHelperMutationPayload: Codable, Equatable, Sendable {
    public let resourceIdentifier: String
    public let resourceUUID: String
    public let expectedOwnership: RuntimeInventoryOwnershipEvidence?
    public let expectedExitedInstance: RuntimeExitedInstance?
    public let stopWitness: RuntimeStopWitness?

    public init(resourceIdentifier: String, resourceUUID: String,
                expectedOwnership: RuntimeInventoryOwnershipEvidence? = nil,
                expectedExitedInstance: RuntimeExitedInstance? = nil, stopWitness: RuntimeStopWitness? = nil) {
        self.resourceIdentifier = resourceIdentifier
        self.resourceUUID = resourceUUID
        self.expectedOwnership = expectedOwnership
        self.expectedExitedInstance = expectedExitedInstance
        self.stopWitness = stopWitness
    }

    func validateWitnesses(operation: ContainerizationHelperOperation, context: RuntimeMutationContext?) throws {
        if let exit = expectedExitedInstance {
            guard operation == .start, exit.isValid,
                  let prior = expectedOwnership, prior.fencingToken == context?.fencingToken else {
                throw ContainerizationHelperServiceError.invalidPayload
            }
        }
        if let witness = stopWitness {
            guard operation == .stop, witness.isValid,
                  let context, context.fencingToken != witness.sourceFencingToken,
                  let prior = expectedOwnership,
                  prior.fencingToken == witness.sourceFencingToken || prior.fencingToken == context.fencingToken else {
                throw ContainerizationHelperServiceError.invalidPayload
            }
        }
        if let prior = expectedOwnership {
            guard HostwrightResourceUUID.isValid(prior.resourceUUID),
                  HostwrightResourceUUID.isValid(prior.projectUUID),
                  HostwrightResourceUUID.isValid(prior.fencingToken),
                  prior.providerID == .appleContainerization,
                  prior.resourceGeneration > 0, prior.projectGeneration > 0,
                  prior.providerGeneration > 0 else {
                throw ContainerizationHelperServiceError.invalidPayload
            }
        }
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
