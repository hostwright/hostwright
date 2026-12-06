import Foundation
import HostwrightControlPlane
import HostwrightCore
import HostwrightRuntime

extension ClusterWorkerRolloutPreparationRepository {
    package struct Candidate: Codable, Equatable, Sendable {
        package let instanceUUID: UUID
        package let resourceIdentifier: String
        package let ownership: RuntimeInventoryOwnershipEvidence

        package init(instanceUUID: UUID, resourceIdentifier: String, ownership: RuntimeInventoryOwnershipEvidence) {
            self.instanceUUID = instanceUUID
            self.resourceIdentifier = resourceIdentifier
            self.ownership = ownership
        }
    }

    struct CandidateReceipt: Codable, Equatable {
        static let action = "cluster.worker-rolling-update.candidate-created"
        static let maximumBytes = 8_192

        let candidate: Candidate
        let authorizationSHA256: String

        static func key(_ authorization: Preparation.Authorization) -> String {
            authorization.dispatch.permit.id.uuidString.lowercased()
        }

        static func id(_ authorization: Preparation.Authorization) -> String {
            HostwrightResourceUUID.legacy(kind: action, identifier: key(authorization))
        }
    }

    package func loadCandidate(
        _ authorization: ClusterWorkerRolloutPreparation.Authorization, assignment: ClusterAcceptedAssignment,
        authority: ClusterWorkerAssignmentAuthority, requireSession: @Sendable () throws -> Void
    ) throws -> Candidate? {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                let digest = try requireOpen(authorization, assignment: assignment, authority: authority, on: connection)
                let candidate = try candidateReceipt(authorization, digest: digest, on: connection)?.candidate
                try requireSession()
                return candidate
            }
        }
    }

    package func recordCandidate(
        _ candidate: Candidate, authorization: ClusterWorkerRolloutPreparation.Authorization, assignment: ClusterAcceptedAssignment,
        authority: ClusterWorkerAssignmentAuthority, requireSession: @Sendable () throws -> Void
    ) throws {
        try candidate.requireMatches(authorization)
        try store.withValidatedConnection { connection in
            try connection.transaction {
                let digest = try requireOpen(authorization, assignment: assignment, authority: authority, on: connection)
                let receipt = CandidateReceipt(candidate: candidate, authorizationSHA256: digest)
                try requireSession()
                if let saved = try candidateReceipt(authorization, digest: digest, on: connection) {
                    guard saved == receipt else { throw ClusterAssignmentStateError.conflictingReplay }
                    return
                }
                let bytes = try ControlPlaneCanonicalJSON.encode(receipt)
                guard bytes.count <= CandidateReceipt.maximumBytes else { throw ClusterAssignmentStateError.invalidBinding }
                let stamp = ISO8601DateFormatter().string(from: Date())
                try connection.run("""
                    INSERT INTO operation_ledger (
                        id, created_at, updated_at, planned_action_type, status, idempotency_key, plan_hash, payload_json_redacted
                    ) VALUES (?, ?, ?, ?, 'recorded', ?, ?, ?)
                    """, bindings: [
                        .text(CandidateReceipt.id(authorization)), .text(stamp), .text(stamp), .text(CandidateReceipt.action),
                        .text(CandidateReceipt.key(authorization)), .text(authorization.planSHA256), .text(String(decoding: bytes, as: UTF8.self))
                    ])
                try requireSession()
            }
        }
    }

    func requireOpen(
        _ authorization: Preparation.Authorization, assignment: ClusterAcceptedAssignment, authority: ClusterWorkerAssignmentAuthority,
        on connection: SQLiteConnection
    ) throws -> String {
        try requireCurrent(authorization, assignment: assignment, authority: authority, on: connection)
        guard let preparation = try saved(authorization, on: connection) else { throw ClusterDisruptionPermitError.stalePermit }
        try requireVerifiedUp(preparation, on: connection)
        let dispatch = authorization.dispatch
        let permit = dispatch.permit
        let digest = try authorization.receiptSHA256()
        let rows = try connection.query("""
            SELECT opened_at_ms FROM cluster_worker_disruption_receipts
            WHERE permit_uuid = ? AND assignment_uuid = ? AND placement_id = ? AND mode = 'rollout'
                AND dispatch_sha256 = ? AND previous_resource_uuid = ? AND expired_unopened_at_ms IS NULL
            """, bindings: [
                .text(CandidateReceipt.key(authorization)), .text(permit.assignment.assignmentUUID.uuidString.lowercased()),
                .text(permit.target.placementID.uuidString.lowercased()), .text(digest),
                .text(dispatch.previousResourceUUID.uuidString.lowercased())
            ])
        guard let row = rows.first, let opened = row[0].flatMap(Int64.init),
              (dispatch.authorizedAtMilliseconds..<authorization.expiresAtMilliseconds).contains(opened) else {
            throw ClusterDisruptionPermitError.stalePermit
        }
        return digest
    }

    func candidateReceipt(
        _ authorization: Preparation.Authorization, digest: String, on connection: SQLiteConnection
    ) throws -> CandidateReceipt? {
        guard let row = try connection.query("""
            SELECT planned_action_type, status, idempotency_key, plan_hash,
                CASE WHEN length(CAST(payload_json_redacted AS BLOB)) BETWEEN 1 AND ? THEN payload_json_redacted END
            FROM operation_ledger WHERE id = ?
            """, bindings: [.int(CandidateReceipt.maximumBytes), .text(CandidateReceipt.id(authorization))]).first else { return nil }
        guard let payload = row[4],
              row == [CandidateReceipt.action, "recorded", CandidateReceipt.key(authorization), authorization.planSHA256, payload],
              let receipt = try? JSONDecoder().decode(CandidateReceipt.self, from: Data(payload.utf8)),
              try ControlPlaneCanonicalJSON.encode(receipt) == Data(payload.utf8), receipt.authorizationSHA256 == digest else {
            throw ClusterAssignmentStateError.conflictingReplay
        }
        try receipt.candidate.requireMatches(authorization)
        return receipt
    }
}

private extension ClusterWorkerRolloutPreparationRepository.Candidate {
    func requireMatches(_ authorization: ClusterWorkerRolloutPreparation.Authorization) throws {
        let dispatch = authorization.dispatch
        let assignment = dispatch.permit.assignment
        guard ownership.resourceUUID == dispatch.replacementResourceUUID.uuidString.lowercased(),
              ownership.projectUUID == assignment.projectUUID.uuidString.lowercased(),
              ownership.fencingToken == assignment.fencingToken.uuidString.lowercased(),
              ownership.providerID == .appleContainerization,
              instanceUUID != dispatch.replacementResourceUUID, instanceUUID != dispatch.previousResourceUUID,
              RuntimeManagedResourceIdentity.isCurrentIdentifier(resourceIdentifier) else {
            throw ClusterAssignmentStateError.invalidBinding
        }
    }
}
