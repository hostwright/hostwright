extension AppleContainerizationRuntimeAdapter {
    func mutationPayload(
        _ action: PlannedRuntimeAction,
        context: RuntimeMutationContext
    ) async throws -> ContainerizationHelperMutationPayload {
        guard RuntimeManagedResourceIdentity.isCurrentIdentifier(action.resourceIdentifier) else {
            throw RuntimeAdapterError.mutationUnavailableByPolicy(
                "Containerization mutation requires an exact v2 Hostwright resource identifier."
            )
        }
        let inventory = try await self.inventory()
        let candidates = inventory.containers.filter {
            $0.name == action.resourceIdentifier || $0.ownership?.resourceUUID == context.resourceUUID
        }
        guard candidates.count == 1, let container = candidates.first,
              container.name == action.resourceIdentifier,
              let prior = container.ownership,
              prior.resourceUUID == context.resourceUUID,
              prior.projectUUID == context.projectResourceUUID,
              prior.resourceGeneration == context.resourceGeneration,
              prior.projectGeneration == context.projectGeneration,
              prior.providerID == context.providerID,
              prior.providerGeneration == context.providerGeneration else {
            throw RuntimeAdapterError.outputParseFailed("Containerization mutation requires exact prior ownership evidence.")
        }
        let labels = Dictionary(uniqueKeysWithValues: container.labels.map { ($0.key, $0.value) })
        guard RuntimeManagedResourceIdentity.identity(from: labels) == action.identity,
              RuntimeManagedResourceIdentity.labelsMatch(labels, identity: action.identity,
                resourceIdentifier: action.resourceIdentifier) else {
            throw RuntimeAdapterError.outputParseFailed("Containerization prior ownership identity changed.")
        }
        if let exit = action.expectedExitedInstance {
            guard action.kind == .start, !action.requiresProcessCompletion, exit.isValid,
                  container.lifecycle == .exited, container.runtimeID == exit.runtimeInstanceID,
                  container.initExit == exit.initExit, prior.fencingToken == context.fencingToken else {
                throw RuntimeAdapterError.outputParseFailed("The exact exited container instance changed before start.")
            }
        }
        if let witness = action.stopWitness {
            guard action.kind == .stop, witness.isValid,
                  context.fencingToken != witness.sourceFencingToken,
                  container.runtimeID == witness.runtimeInstanceID, container.lifecycle == .running,
                  prior.fencingToken == witness.sourceFencingToken || prior.fencingToken == context.fencingToken else {
                throw RuntimeAdapterError.outputParseFailed("The exact running container instance changed before stop.")
            }
        }
        return ContainerizationHelperMutationPayload(
            resourceIdentifier: action.resourceIdentifier,
            resourceUUID: context.resourceUUID,
            expectedOwnership: prior,
            expectedExitedInstance: action.expectedExitedInstance, stopWitness: action.stopWitness
        )
    }

    func event(
        _ action: PlannedRuntimeAction,
        result: ContainerizationHelperMutationResult,
        verb: String
    ) -> RuntimeEvent {
        RuntimeEvent(
            identity: action.identity,
            message: "\(verb) and verified managed service \(action.identity.displayName).",
            resourceIdentifier: result.resourceIdentifier
        )
    }
}
