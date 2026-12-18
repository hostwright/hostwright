import HostwrightState

struct DNSRefreshRecovery {
    let predecessor: NetworkStateExpectedVersion
    let publication: ProjectDNSRefreshPublication?
    let requiresRefresh: Bool

    static func resolve(
        existing: ProjectDNSStateRecord, store: SQLiteStateStore, helper: any ProjectDNSHelperDriving,
        capability: String, planHash: String, desiredSHA256: String
    ) async throws -> Self {
        let persisted = NetworkStateExpectedVersion(generation: existing.generation, fencingToken: existing.fencingToken)
        let candidates = try ProjectDNSRefreshPublication.candidates(after: existing, capability: capability, store: store)
        let unchanged = Self(predecessor: persisted, publication: nil, requiresRefresh: false)
        guard !candidates.isEmpty else { return unchanged }

        func isActive(_ version: NetworkStateExpectedVersion) async throws -> Bool {
            let status = try await helper.status(identity: .init(projectUUID: existing.projectUUID, dnsUUID: existing.id,
                generation: version.generation, fencingToken: version.fencingToken))
            switch status.disposition {
            case .active: return true
            case .conflicting: return false
            case .absent, .quarantined: throw StateStoreError.invalidRecord("Interrupted DNS publication is unavailable.")
            }
        }

        for entry in candidates.sorted(by: { $0.version.generation > $1.version.generation }) {
            guard try await isActive(entry.version) else { continue }
            // An exact replay keeps the operation's original fence. A different
            // plan must supersede the actual publication, even when withdrawing
            // back to the records that SQLite still considers current.
            if entry.planHash == planHash, entry.desiredSHA256 == desiredSHA256 {
                return Self(predecessor: entry.prior, publication: candidates.first { $0.version == entry.prior },
                            requiresRefresh: true)
            }
            return Self(predecessor: entry.version, publication: entry, requiresRefresh: true)
        }
        guard try await isActive(persisted) else {
            throw StateStoreError.invalidRecord("No interrupted DNS operation owns the active helper generation.")
        }
        return unchanged
    }
}
