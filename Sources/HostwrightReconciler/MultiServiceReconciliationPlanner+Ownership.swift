import HostwrightCore
import HostwrightRuntime

extension MultiServiceReconciliationPlanner {
    static func requireRetirementOwnership(
        previousPlacement: ClusterPlacementSlice, retained: Set<RuntimeServiceIdentity>,
        observed: [RuntimeServiceIdentity: ObservedRuntimeService], desiredStates: [DesiredRuntimeState]
    ) throws {
        let placements = try previousPlacement.ownershipPlacements()
        let hints = Dictionary(grouping: desiredStates.flatMap(\.ownedResourceHints), by: \.identity)
        let project = previousPlacement.projectUUID.uuidString.lowercased()
        for (identity, placement) in placements where !retained.contains(identity) {
            guard let resource = observed[identity], resource.lifecycleState != .missing else { continue }
            let matching = hints[identity, default: []].filter { $0.resourceIdentifier == resource.resourceIdentifier }
            let expected = Set(matching.compactMap(\.ownership))
            guard expected.count == 1, let ownership = resource.ownership, expected.contains(ownership),
                  ownership.projectUUID == project, ownership.resourceUUID == placement.placementID.uuidString.lowercased() else {
                throw MultiServiceReconciliationError.ownershipRequired(resource.resourceIdentifier)
            }
        }
    }

    static func rejectResourceCollisions(
        observed: [ObservedRuntimeService],
        expectedByIdentity: [RuntimeServiceIdentity: DesiredRuntimeService],
        expectedByResourceIdentifier: [String: RuntimeServiceIdentity],
        unmanagedResourceIdentifiers: Set<String>,
        desiredStates: [DesiredRuntimeState]
    ) throws {
        if let collision = Set(expectedByResourceIdentifier.keys)
            .intersection(unmanagedResourceIdentifiers)
            .sorted()
            .first {
            throw MultiServiceReconciliationError.unmanagedResourceCollision(collision)
        }

        for service in observed {
            if let expectedIdentity = expectedByResourceIdentifier[service.resourceIdentifier],
               expectedIdentity != service.identity {
                throw MultiServiceReconciliationError.unmanagedResourceCollision(
                    service.resourceIdentifier
                )
            }
            if expectedByIdentity[service.identity] != nil {
                guard hasExactOwnershipHint(
                        for: service,
                        desiredStates: desiredStates
                      ) else {
                    throw MultiServiceReconciliationError.unmanagedResourceCollision(
                        service.resourceIdentifier
                    )
                }
            }
        }
    }

    private static func hasExactOwnershipHint(
        for observed: ObservedRuntimeService,
        desiredStates: [DesiredRuntimeState]
    ) -> Bool {
        desiredStates
            .flatMap(\.ownedResourceHints)
            .contains { hint in
                guard hint.identity == observed.identity,
                      hint.resourceIdentifier == observed.resourceIdentifier,
                      let ownership = hint.ownership else {
                    return false
                }
                return HostwrightResourceUUID.isValid(ownership.resourceUUID) &&
                    HostwrightResourceUUID.isValid(ownership.projectUUID) &&
                    HostwrightResourceUUID.isValid(ownership.fencingToken) &&
                    ownership.resourceGeneration > 0 &&
                    ownership.projectGeneration > 0 &&
                    ownership.providerGeneration > 0 &&
                    RuntimeProviderID.knownValues.contains(ownership.providerID)
            }
    }

    static func requireOwnership(
        observed: ObservedRuntimeService,
        desiredStates: [DesiredRuntimeState]
    ) throws {
        let hint = desiredStates
            .flatMap(\.ownedResourceHints)
            .first {
                $0.identity == observed.identity &&
                    $0.resourceIdentifier == observed.resourceIdentifier
            }
        guard let ownership = hint?.ownership,
              HostwrightResourceUUID.isValid(ownership.resourceUUID),
              HostwrightResourceUUID.isValid(ownership.projectUUID),
              HostwrightResourceUUID.isValid(ownership.fencingToken),
              ownership.resourceGeneration > 0,
              ownership.projectGeneration > 0,
              ownership.providerGeneration > 0,
              RuntimeProviderID.knownValues.contains(ownership.providerID) else {
            throw MultiServiceReconciliationError.ownershipRequired(
                observed.resourceIdentifier
            )
        }
    }
}
