import CryptoKit
import Foundation
import HostwrightCore

/// A refresh can reach the helper before its SQLite compare-and-swap.
package struct ProjectDNSRefreshPublication: Sendable {
    package let version: NetworkStateExpectedVersion
    package let prior: NetworkStateExpectedVersion
    package let planHash: String
    package let desiredSHA256: String

    private struct Intent: Decodable {
        let schemaVersion: Int
        let action, projectUUID, dnsUUID, providerID, capabilitySHA256, desiredSHA256: String
        let stateGeneration, providerGeneration, priorStateGeneration: Int64
        let priorFence: String
    }

    private static let invalid = StateStoreError.invalidRecord("Unverified project DNS refresh history.")

    private init(row: [String?], existing: ProjectDNSStateRecord, capability: String) throws {
        guard let id = row[0], let hash = row[1], let fence = row[2], let json = row[3],
              json.utf8.count <= 1048576,
              let intent = try? JSONDecoder().decode(Intent.self, from: Data(json.utf8)),
              intent.schemaVersion == 1, intent.action == "refresh", intent.projectUUID == existing.projectUUID,
              intent.dnsUUID == existing.id, intent.providerID == existing.providerID,
              intent.providerGeneration == existing.providerGeneration, intent.capabilitySHA256 == capability,
              intent.priorStateGeneration >= existing.generation, intent.stateGeneration > 0, intent.stateGeneration < Int64.max,
              intent.stateGeneration - 1 == intent.priorStateGeneration,
              row[4] == SHA256.hash(data: Data(json.utf8)).map({ String(format: "%02x", $0) }).joined(),
              id == HostwrightResourceUUID.legacy(kind: "project-dns-operation",
                  identifier: "\(hash):refresh:\(intent.stateGeneration):\(intent.desiredSHA256)"),
              fence == HostwrightResourceUUID.legacy(kind: "project-dns-fence", identifier: id)
        else { throw Self.invalid }
        planHash = hash
        desiredSHA256 = intent.desiredSHA256
        version = .init(generation: intent.stateGeneration, fencingToken: fence)
        prior = .init(generation: intent.priorStateGeneration, fencingToken: intent.priorFence)
    }

    private static func history(
        _ existing: ProjectDNSStateRecord, capability: String, on connection: SQLiteConnection
    ) throws -> [Self] {
        let rows = try connection.query("""
            SELECT og.id, og.plan_hash, og.fencing_token, og.intent_json_redacted, og.group_idempotency_key
            FROM operation_groups og JOIN projects p ON p.id = og.project_id
            WHERE p.resource_uuid = ? AND og.group_kind = 'project-dns' AND og.planned_action_type = 'refresh'
              AND og.status = 'interrupted' AND og.checkpoint = 'refresh-not-committed'
              AND og.lock_owner IS NULL AND og.lock_expires_at IS NULL
              AND json_extract(og.intent_json_redacted, '$.stateGeneration') > ?
            LIMIT 33
            """, bindings: [.text(existing.projectUUID), .int64(existing.generation)])
        guard rows.count <= 32 else { throw invalid }
        let entries = try rows.map { try Self(row: $0, existing: existing, capability: capability) }
        for entry in entries {
            var cursor = entry.prior
            while cursor.generation > existing.generation {
                let matches = entries.filter { $0.version == cursor }
                guard matches.count == 1 else { throw invalid }
                cursor = matches[0].prior
            }
            guard cursor.fencingToken == existing.fencingToken else { throw invalid }
        }
        return entries
    }

    package static func candidates(
        after existing: ProjectDNSStateRecord, capability: String, store: SQLiteStateStore
    ) throws -> [Self] {
        try store.withValidatedConnection(readOnly: true) {
            try history(existing, capability: capability, on: $0)
        }
    }

    /// Recheck every intervening fence in the transaction that publishes the new record.
    func validate(
        from existing: ProjectDNSStateRecord, to record: ProjectDNSStateRecord,
        capability: String, on connection: SQLiteConnection
    ) throws {
        guard existing.lifecycleState == .available, record.lifecycleState == .available,
              record.providerGeneration == existing.providerGeneration, record.generation == version.generation + 1
        else { throw Self.invalid }
        let rows = try connection.query("""
            SELECT og.id, og.plan_hash, og.fencing_token, og.intent_json_redacted, og.group_idempotency_key
            FROM operation_groups og JOIN projects p ON p.id = og.project_id
            WHERE p.resource_uuid = ? AND og.id = ? AND og.group_kind = 'project-dns'
              AND og.planned_action_type = 'refresh' AND og.status = 'active'
            """, bindings: [.text(existing.projectUUID), .text(record.operationGroupID)])
        guard rows.count == 1 else { throw Self.invalid }
        let successor = try Self(row: rows[0], existing: existing, capability: capability)
        guard successor.prior == version, successor.desiredSHA256 == record.desiredSHA256,
              successor.version.fencingToken == record.fencingToken else { throw Self.invalid }
        let entries = try Self.history(existing, capability: capability, on: connection)
        guard entries.contains(where: { $0.version == version }) else { throw Self.invalid }
    }
}

struct ProjectDNSRecreateOperationIntent: Decodable {
    let schemaVersion: Int
    let action: String
    let projectUUID: String
    let dnsUUID: String
    let stateGeneration: Int64
    let providerID: String
    let providerGeneration: Int
    let capabilitySHA256: String
    let desiredSHA256: String
    let priorStateGeneration: Int64?
    let priorFence: String?
}
