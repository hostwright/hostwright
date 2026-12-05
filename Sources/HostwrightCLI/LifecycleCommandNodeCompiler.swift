import HostwrightCore
import HostwrightReconciler
import HostwrightRuntime

extension LifecycleCommandPlanCompiler {
    func compileNodes(
        drafts: [MultiServiceLifecycleNodeDraft],
        options: LifecycleCLIOptions,
        preparation: LifecycleCommandPreparation
    ) throws -> (
        nodes: [LifecyclePlanNode],
        desiredByNode: [String: DesiredRuntimeService],
        imageRequirements: [LifecycleLocalImageRequirement]
    ) {
        let bindingByIdentity = Dictionary(
            preparation.resourceBindings.map { ($0.identity, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let createIdentities = Set(
            drafts.filter { $0.action == .create }.map(\.identity)
        )
        var desiredByNode: [String: DesiredRuntimeService] = [:]
        var imageRequirements = Set<LifecycleImageRequirementKey>()
        var nodes: [LifecyclePlanNode] = []

        for draft in drafts {
            let existing = bindingByIdentity[draft.identity]
            let needsExistingOwnership = draft.action != .create &&
                !createIdentities.contains(draft.identity)
            if needsExistingOwnership {
                guard let existing,
                      existing.resourceIdentifier == draft.resourceIdentifier else {
                    throw LifecycleCommandRunnerError.ambiguousOwnership(
                        draft.resourceIdentifier
                    )
                }
            }

            let resourceUUID = existing?.resourceUUID ?? draft.clusterPlacement?.placementID.uuidString.lowercased()
                ?? HostwrightResourceUUID.legacy(
                kind: "service",
                identifier: "\(preparation.projectID):\(draft.identity.displayName)"
            )
            let resourceGeneration: Int
            if createIdentities.contains(draft.identity), let existing {
                resourceGeneration = max(existing.resourceGeneration + 1, preparation.nextResourceGenerations[resourceUUID] ?? 1)
            } else {
                resourceGeneration = existing?.resourceGeneration ?? preparation.nextResourceGenerations[resourceUUID] ?? 1
            }
            let desiredJSON = try desiredSpecificationJSON(draft.desiredService)
            let compensation = compensation(
                for: draft.action,
                hasDesiredService: draft.desiredService != nil,
                timeoutSeconds: options.timeoutSeconds
            )
            let node = try LifecyclePlanNode(
                key: draft.key,
                action: draft.action,
                serviceName: draft.identity.displayName,
                resourceIdentifier: draft.resourceIdentifier,
                resourceUUID: resourceUUID,
                resourceGeneration: resourceGeneration,
                fencingToken: preparation.planFencingToken,
                dependencies: draft.dependencies,
                preconditions: draft.preconditions,
                postconditions: draft.postconditions,
                timeoutSeconds: options.timeoutSeconds,
                compensation: compensation,
                desiredSpecificationJSONRedacted: desiredJSON,
                clusterPlacement: draft.clusterPlacement
            )
            nodes.append(node)
            if let desired = draft.desiredService {
                desiredByNode[draft.key] = desired
                if draft.action == .create {
                    imageRequirements.insert(
                        LifecycleImageRequirementKey(
                            reference: desired.image,
                            operatingSystem: desired.platformOperatingSystem,
                            architecture: desired.platformArchitecture
                        )
                    )
                }
            }
        }
        return (
            nodes,
            desiredByNode,
            imageRequirements.sorted().map {
                LifecycleLocalImageRequirement(
                    reference: $0.reference,
                    operatingSystem: $0.operatingSystem,
                    architecture: $0.architecture
                )
            }
        )
    }

    private func compensation(
        for action: LifecyclePlanAction,
        hasDesiredService: Bool,
        timeoutSeconds: Int
    ) -> LifecycleCompensation? {
        switch action {
        case .create:
            LifecycleCompensation(action: .delete, timeoutSeconds: timeoutSeconds)
        case .start:
            LifecycleCompensation(action: .stop, timeoutSeconds: timeoutSeconds)
        case .stop:
            LifecycleCompensation(action: .start, timeoutSeconds: timeoutSeconds)
        case .restart:
            LifecycleCompensation(action: .restart, timeoutSeconds: timeoutSeconds)
        case .delete:
            hasDesiredService
                ? LifecycleCompensation(action: .create, timeoutSeconds: timeoutSeconds)
                : nil
        default:
            nil
        }
    }

    private func desiredSpecificationJSON(
        _ service: DesiredRuntimeService?
    ) throws -> String {
        guard let service else {
            return "{}"
        }
        return try LifecycleRevisionCodec.redactedDesiredJSON(for: service)
    }
}

struct LifecycleImageRequirementKey: Hashable, Comparable {
    let reference: String
    let operatingSystem: String
    let architecture: String

    static func < (
        lhs: LifecycleImageRequirementKey,
        rhs: LifecycleImageRequirementKey
    ) -> Bool {
        (lhs.reference, lhs.operatingSystem, lhs.architecture) <
            (rhs.reference, rhs.operatingSystem, rhs.architecture)
    }
}

extension LifecycleCommandPlanCompiler {
    func bindAssignedUpdateNodes(
        _ nodes: [LifecyclePlanNode], desiredByNode: [String: DesiredRuntimeService], placement: ClusterAssignedPlacement
    ) throws -> [LifecyclePlanNode] {
        let placements = try placement.slice.ownershipPlacements()
        let localServices = Set(placement.slice.mapping.desiredState.services.map(\.logicalServiceName))
        let remoteDependencies = Dictionary(grouping: placement.slice.remoteDependencies, by: \.dependent)
        return try nodes.map { node in
            guard let service = desiredByNode[node.key], let ownership = placements[service.identity] else {
                throw MultiServiceReconciliationError.clusterPlacementScopeMismatch
            }
            let remoteConditions = Set(remoteDependencies[service.identity, default: []].compactMap { gate -> LifecyclePlanCondition? in
                let prerequisite = gate.requiredReplica.serviceName
                guard !localServices.contains(prerequisite) else { return nil }
                return LifecyclePlanCondition(
                    kind: "dependency-\(gate.condition.rawValue)",
                    subject: "\(service.identity.projectName)/\(prerequisite)", expectedValue: "true"
                )
            })
            return try LifecyclePlanNode(
                key: node.key, action: node.action, serviceName: node.serviceName, resourceIdentifier: node.resourceIdentifier,
                resourceUUID: node.resourceUUID, resourceGeneration: node.resourceGeneration, fencingToken: node.fencingToken,
                dependencies: node.dependencies, preconditions: node.preconditions.filter { !remoteConditions.contains($0) },
                postconditions: node.postconditions, timeoutSeconds: node.timeoutSeconds, compensation: node.compensation,
                desiredSpecificationJSONRedacted: node.desiredSpecificationJSONRedacted, clusterPlacement: ownership
            )
        }
    }
}
