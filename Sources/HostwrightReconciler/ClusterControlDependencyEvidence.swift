import Foundation
import HostwrightState

package struct ClusterControlDependencyEvidence: Sendable {
    private let facts: [ClusterDependencyTarget: ClusterDependencyFact]
    private let receivedAt: Int64
    private let validateSources: @Sendable () throws -> Void

    package init(facts: [ClusterDependencyFact], now: Date = Date(), validateSources: @escaping @Sendable () throws -> Void) throws {
        guard facts.count <= 4_096, let receivedAt = Self.milliseconds(now), Set(facts.map(\.target)).count == facts.count else {
            throw ClusterDependencyFactError.invalidFact
        }
        for fact in facts {
            try fact.requireValid()
            guard fact.observedAtMilliseconds - receivedAt <= ClusterDependencyFactRepository.maximumClockLeadMilliseconds else {
                throw ClusterDependencyFactError.invalidFact
            }
        }
        self.facts = Dictionary(uniqueKeysWithValues: facts.map { ($0.target, $0) })
        self.receivedAt = receivedAt
        self.validateSources = validateSources
    }

    package func requireScope(_ scope: ClusterLifecyclePlanScope) throws {
        let required = Set(scope.remoteGates.map(\.required))
        guard facts.values.allSatisfy({ $0.clusterOperationUUID == scope.operationUUID && required.contains($0.target) }) else {
            throw ClusterDependencyFactError.unauthorizedSource
        }
    }

    package func requireCurrent(now: Date = Date()) throws {
        try validateSources()
        guard !facts.isEmpty else { return }
        guard let current = Self.milliseconds(now), isReceiptCurrent(at: current),
              facts.values.allSatisfy({ Self.isFresh($0, current: current) }) else { throw ClusterDependencyFactError.staleObservation }
    }

    func matches(_ gate: ClusterLifecycleDependencyGate, operation: UUID, now: Date) throws -> Bool {
        guard let fact = facts[gate.required], let current = Self.milliseconds(now), isReceiptCurrent(at: current),
              Self.isFresh(fact, current: current) else { return false }
        try validateSources()
        return try gate.matches(fact, operationUUID: operation)
    }

    private func isReceiptCurrent(at current: Int64) -> Bool {
        (current - ClusterDependencyFactRepository.maximumReadyAgeMilliseconds...current).contains(receivedAt)
    }

    private static func isFresh(_ fact: ClusterDependencyFact, current: Int64) -> Bool {
        fact.observedAtMilliseconds >= current - ClusterDependencyFactRepository.maximumReadyAgeMilliseconds
    }

    private static func milliseconds(_ date: Date) -> Int64? {
        guard let value = Int64(exactly: (date.timeIntervalSince1970 * 1_000).rounded(.down)), value >= 0 else { return nil }
        return value
    }
}
