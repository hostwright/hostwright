import Foundation

struct SchedulerTopologyScoring {
    private static let scale = SchedulerEngineContractValidation.scale
    private static let maximumPreferredReward: Int64 = 2_500
    private static let maximumPreferredPenalty: Int64 = 3_500

    private struct SpreadKey: Hashable {
        let topologyKey: String
        let groupID: String?
    }

    private struct DomainCounts {
        let values: [String: Int64]
        let minimum: Int64
        let maximum: Int64
        let uniqueMinimum: Bool

        init(_ values: [String: Int64]) {
            self.values = values
            let minimum = values.values.min() ?? 0
            self.minimum = minimum
            maximum = values.values.max() ?? 0
            uniqueMinimum = values.values.filter { $0 == minimum }.count == 1
        }

        func projectingPlacement(in domain: String) -> (skew: Int64, candidateFromMinimum: Int64)? {
            guard let current = values[domain] else { return nil }
            let candidate = current + 1
            let projectedMinimum = uniqueMinimum && current == minimum ? candidate : minimum
            return (max(maximum, candidate) - projectedMinimum, candidate - projectedMinimum)
        }
    }

    private let preference: SchedulerTopologyPreference
    private let softSpreads: [SchedulerHardTopologySpread]
    private let legacySpreadKey: SpreadKey?
    private let countBySpread: [SpreadKey: DomainCounts]
    private let observationsByNode: [UUID: Set<UUID>]

    init(
        workload: SchedulerWorkload,
        nodeTopologyDomains: [UUID: [String: String]],
        observations: [SchedulerEngineObservation]
    ) {
        let preference = workload.topology
        self.preference = preference
        let spreads = workload.requirements.affinity.topologySpreads.filter { $0.whenUnsatisfiable == .scheduleAnyway }
        softSpreads = spreads
        let legacyKey = spreads.isEmpty ? preference.spreadKey.map {
            SpreadKey(topologyKey: $0, groupID: preference.groupID)
        } : nil
        legacySpreadKey = legacyKey
        var keys = Set(spreads.map { SpreadKey(topologyKey: $0.topologyKey, groupID: $0.groupID) })
        if let legacyKey { keys.insert(legacyKey) }

        let usesWorkloadPreferences = !preference.affinityWorkloadIDs.isEmpty || !preference.antiAffinityWorkloadIDs.isEmpty
        let relevant = keys.isEmpty && !usesWorkloadPreferences ? [] : observations.filter { $0.workloadID != workload.workloadID }
        if usesWorkloadPreferences {
            observationsByNode = relevant.reduce(into: [:]) { result, observation in
                result[observation.nodeID, default: []].insert(observation.workloadID)
            }
        } else {
            observationsByNode = [:]
        }

        countBySpread = keys.reduce(into: [:]) { result, key in
            var counts: [String: Int64] = [:]
            for labels in nodeTopologyDomains.values {
                if let domain = labels[key.topologyKey] { counts[domain] = 0 }
            }
            for observation in relevant where key.groupID == nil || key.groupID == observation.topologyGroupID {
                if let domain = nodeTopologyDomains[observation.nodeID]?[key.topologyKey] {
                    counts[domain, default: 0] += 1
                }
            }
            result[key] = DomainCounts(counts)
        }
    }

    func score(on node: SchedulerNode) throws -> Int64 {
        var score = Self.scale / 2
        if !softSpreads.isEmpty {
            let total = softSpreads.reduce(Int64(0)) { $0 + (spreadScore($1, on: node)?.points ?? 0) }
            score = total / Int64(softSpreads.count)
        } else if let key = legacySpreadKey, let domain = node.topologyDomains[key.topologyKey],
                  let counts = countBySpread[key] {
            if counts.maximum == 0 {
                score = Self.scale
            } else {
                let candidate = (counts.values[domain] ?? 0) + 1
                let denominator = counts.maximum + 1
                score = max(0, denominator - min(candidate, denominator)) * Self.scale / denominator
            }
        }
        if let key = preference.spreadKey, let domain = node.topologyDomains[key],
           preference.preferredDomainValues.contains(domain) {
            score = max(score, 8_500)
        }

        let observed = observationsByNode[node.nodeID] ?? []
        if preference.affinityWorkloadIDs.contains(where: observed.contains) {
            score = min(Self.scale, score + 2_500)
        }
        if preference.antiAffinityWorkloadIDs.contains(where: observed.contains) {
            score = max(0, score - 4_000)
        }
        let (reward, penalty) = try selectorAdjustments(on: node)
        let rewardRange = preference.preferredAffinity.isEmpty ? 0 : Self.maximumPreferredReward
        let penaltyRange = preference.preferredAntiAffinity.isEmpty ? 0 : Self.maximumPreferredPenalty
        let topologyRange = Self.scale - rewardRange - penaltyRange
        return score * topologyRange / Self.scale + penaltyRange + reward - penalty
    }

    func explanation(on node: SchedulerNode) throws -> [String] {
        let (reward, penalty) = try selectorAdjustments(on: node)
        var details: [String] = []
        if !preference.preferredAffinity.isEmpty { details.append("score:preferred-affinity:reward=\(reward)") }
        if !preference.preferredAntiAffinity.isEmpty { details.append("score:preferred-anti-affinity:penalty=\(penalty)") }
        for spread in softSpreads {
            let key = String(spread.topologyKey.prefix(256))
            let limit = "max-skew=\(spread.maxSkew)"
            if let score = spreadScore(spread, on: node) {
                details.append("score:schedule-anyway:\(key):\(limit):projected-skew=\(score.skew):points=\(score.points)")
            } else {
                details.append("score:schedule-anyway:\(key):\(limit):missing-domain:points=0")
            }
        }
        return details
    }

    private func spreadScore(
        _ spread: SchedulerHardTopologySpread, on node: SchedulerNode
    ) -> (skew: Int64, points: Int64)? {
        let key = SpreadKey(topologyKey: spread.topologyKey, groupID: spread.groupID)
        guard let domain = node.topologyDomains[key.topologyKey],
              let projected = countBySpread[key]?.projectingPlacement(in: domain) else { return nil }
        let limit = Int64(spread.maxSkew)
        let excess = max(0, projected.skew - limit)
        let penalty = projected.candidateFromMinimum + excess
        return (projected.skew, Self.scale * limit / (limit + penalty))
    }

    private func selectorAdjustments(on node: SchedulerNode) throws -> (reward: Int64, penalty: Int64) {
        try (
            weightedAdjustment(preference.preferredAffinity, labels: node.snapshot.labels, maximum: Self.maximumPreferredReward),
            weightedAdjustment(preference.preferredAntiAffinity, labels: node.snapshot.labels, maximum: Self.maximumPreferredPenalty)
        )
    }

    private func weightedAdjustment(
        _ preferences: [SchedulerWeightedLabelSelectorPreference], labels: [String: String], maximum: Int64
    ) throws -> Int64 {
        guard !preferences.isEmpty else { return 0 }
        let totalWeight = try SchedulerCheckedMath.sum(preferences.map(\.weight), field: "preferred-selector-total-weight")
        let matchedWeight = try SchedulerCheckedMath.sum(
            preferences.filter { $0.selector.matches(labels) }.map(\.weight), field: "preferred-selector-matched-weight"
        )
        return try SchedulerCheckedMath.multiply(matchedWeight, maximum, field: "preferred-selector-score") / totalWeight
    }
}
