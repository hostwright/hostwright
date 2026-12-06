import Foundation
import HostwrightManifest

public enum ClusterDisruptionMode: Sendable {
    case rollout
    case drain(nodeUUID: UUID)
}

public struct ClusterDisruptionWave: Equatable, Sendable {
    public struct Held: Equatable, Sendable {
        public let replica: ClusterReplicaPlacement
        public let availableAfterDisruption: Int
        public let minimumAvailable: Int
    }

    public let admitted: [ClusterReplicaPlacement]
    public let held: [Held]
}

public struct ClusterDisruptionPlanner: Sendable {
    public let mode: ClusterDisruptionMode
    private let replicas: Set<ClusterReplicaPlacement>
    private let minimumByService: [String: Int]
    private let drainHoldServices: Set<String>

    public init(
        manifest: HostwrightManifest, placements: ClusterPlacementMap, controlNodeUUID: UUID, mode: ClusterDisruptionMode
    ) throws {
        try self.init(manifest: manifest, placements: placements, controlNodeUUID: controlNodeUUID, mode: mode,
                      committedMaximumUnavailable: [:])
    }

    init(
        manifest: HostwrightManifest, placements: ClusterPlacementMap, controlNodeUUID: UUID, mode: ClusterDisruptionMode,
        committedMaximumUnavailable: [String: Int]
    ) throws {
        let issues = ManifestValidator.validate(manifest)
        guard issues.isEmpty else { throw ManifestParseError.failed(issues) }
        try placements.validate(manifest: manifest, nodeUUID: controlNodeUUID, controlNodeUUID: controlNodeUUID)
        self.mode = mode
        self.replicas = Set(placements.replicas)
        drainHoldServices = Set(manifest.services.lazy.filter { service in
            !service.secretEnv.isEmpty || !service.clusterControlHostFeatures.isEmpty ||
                service.mounts.contains { $0.kind == .volume }
        }.map(\.name))
        self.minimumByService = Dictionary(uniqueKeysWithValues: manifest.services.map { service in
            let budget = service.scheduling?.disruption
            let maxUnavailable = budget?.maxUnavailable ?? service.replicas
            let declared = budget?.minAvailable ?? (service.replicas - maxUnavailable)
            let minimum: Int
            switch mode {
            case .rollout where service.update.strategy == .rolling:
                let requested = service.update.maxUnavailable
                let limit = min(requested, committedMaximumUnavailable[service.name, default: requested])
                minimum = max(declared, service.replicas - limit)
            case .rollout, .drain:
                minimum = declared
            }
            return (service.name, minimum)
        })
    }

    func minimumAvailable(for serviceName: String) throws -> Int {
        guard let minimum = minimumByService[serviceName] else { throw ClusterDisruptionPlanningError.invalidAvailability }
        return minimum
    }

    public func nextWave(
        orderedCandidates: [ClusterReplicaPlacement], freshAvailable: Set<ClusterReplicaPlacement>,
        disruptionsInFlight: Set<ClusterReplicaPlacement>, promotedReplacements: Set<ClusterReplicaPlacement>
    ) throws -> ClusterDisruptionWave {
        let candidates = Set(orderedCandidates)
        guard candidates.count == orderedCandidates.count, candidates.isSubset(of: replicas), freshAvailable.isSubset(of: replicas),
              disruptionsInFlight.isSubset(of: replicas), candidates.isDisjoint(with: disruptionsInFlight),
              promotedReplacements.isSubset(of: disruptionsInFlight), promotedReplacements.isSubset(of: freshAvailable) else {
            throw ClusterDisruptionPlanningError.invalidAvailability
        }
        if case .drain(let nodeUUID) = mode {
            guard promotedReplacements.isEmpty, candidates.allSatisfy({ $0.nodeUUID == nodeUUID }) else {
                throw ClusterDisruptionPlanningError.invalidAvailability
            }
            let blocked = Set(candidates.map(\.serviceName)).intersection(drainHoldServices)
            guard blocked.isEmpty else { throw ClusterDisruptionPlanningError.statefulDrainBlocked(blocked.sorted()) }
        }

        var currentlyAvailable = freshAvailable.subtracting(disruptionsInFlight.subtracting(promotedReplacements))
        var count = Dictionary(grouping: currentlyAvailable, by: \.serviceName).mapValues(\.count)
        var admitted: [ClusterReplicaPlacement] = []
        var held: [ClusterDisruptionWave.Held] = []
        for replica in orderedCandidates {
            let minimum = try minimumAvailable(for: replica.serviceName)
            let removesAvailable = currentlyAvailable.contains(replica)
            let after = count[replica.serviceName, default: 0] - (removesAvailable ? 1 : 0)
            if after < minimum {
                held.append(.init(replica: replica, availableAfterDisruption: after, minimumAvailable: minimum))
            } else {
                admitted.append(replica)
                if removesAvailable {
                    currentlyAvailable.remove(replica)
                    count[replica.serviceName] = after
                }
            }
        }
        return ClusterDisruptionWave(admitted: admitted, held: held)
    }
}

public enum ClusterDisruptionPlanningError: Error, Equatable, Sendable {
    case invalidAvailability
    case statefulDrainBlocked([String])
}
