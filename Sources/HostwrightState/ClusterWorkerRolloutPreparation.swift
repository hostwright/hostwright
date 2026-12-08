import Crypto
import Foundation
import HostwrightControlPlane
import HostwrightCore
import HostwrightRuntime

package struct ClusterWorkerRolloutPreparation: Codable, Equatable, Sendable {
    package struct Authorization: Codable, Equatable, Sendable {
        package let dispatch: ClusterDisruptionDispatch
        package let observation: ClusterDependencyFact
        package let confirmationSHA256: String
        package let planSHA256: String
        package let manifestSHA256: String
        package let serverSHA256: String
        package let expiresAtMilliseconds: Int64

        package init(wave: ClusterDisruptionPermitRepository.AuthorizedWave, dispatch: ClusterDisruptionDispatch) throws {
            guard let activated = wave.targets.first(where: { $0.dispatch == dispatch }),
                  let approved = wave.approval.targets.first(where: {
                      $0.placement.identifier(projectUUID: dispatch.permit.assignment.projectUUID) ==
                          dispatch.permit.target.placementID.uuidString.lowercased()
                  }),
                  let serverSHA256 = approved.serverSHA256, approved.controlPreparationSHA256 == nil,
                  approved.assignment == dispatch.permit.assignment,
                  approved.previousResourceUUID == dispatch.previousResourceUUID,
                  approved.replacementResourceUUID == dispatch.replacementResourceUUID else {
                throw ClusterDisruptionPermitError.invalidScope
            }
            self.dispatch = dispatch
            observation = activated.observation
            confirmationSHA256 = try wave.approval.sha256()
            planSHA256 = approved.workerPlanSHA256
            manifestSHA256 = wave.approval.desiredManifestSHA256
            self.serverSHA256 = serverSHA256
            expiresAtMilliseconds = wave.expiresAtMilliseconds
            try validate()
        }

        package func validate() throws {
            let permit = dispatch.permit
            try dispatch.requirePredecessorObservation(observation)
            guard [confirmationSHA256, planSHA256, manifestSHA256, serverSHA256].allSatisfy(Self.validDigest),
                  planSHA256 != permit.assignment.nodePlanSHA256, manifestSHA256 != permit.assignment.manifestSHA256,
                  permit.target.projectUUID == permit.assignment.projectUUID, permit.target.assignmentGeneration == permit.assignment.generation,
                  dispatch.previousResourceUUID != dispatch.replacementResourceUUID,
                  dispatch.previousObservationSequence > 0, dispatch.authorizedAtMilliseconds > 0,
                  expiresAtMilliseconds > dispatch.authorizedAtMilliseconds,
                  expiresAtMilliseconds - dispatch.authorizedAtMilliseconds <= 120_000 else {
                throw ClusterDisruptionPermitError.invalidScope
            }
        }

        func receiptSHA256() throws -> String {
            ClusterWorkerRolloutPreparation.sha256(String(decoding: try ControlPlaneCanonicalJSON.encode(self), as: UTF8.self))
        }

        fileprivate static func validDigest(_ value: String) -> Bool { value.wholeMatch(of: /[a-f0-9]{64}/) != nil }
    }

    package let authorization: Authorization
    package let canonicalPlan: String
    package let nativePredecessorUUID: UUID
    let retainedUpGroupID: String
    let retainedUpIntentSHA256: String
    package let nativePredecessor: RuntimeInventoryOwnershipEvidence
    package let predecessorResourceIdentifier: String
    let projectID: String

    package init(
        authorization: Authorization, canonicalPlan: String, retainedUpGroup: OperationGroupRecord, owner: OwnershipRecord,
        nativePredecessorUUID: UUID
    ) throws {
        guard let projectID = retainedUpGroup.projectID, let projectUUID = owner.projectResourceUUID else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        self.authorization = authorization
        self.canonicalPlan = canonicalPlan
        self.nativePredecessorUUID = nativePredecessorUUID
        retainedUpGroupID = retainedUpGroup.id
        retainedUpIntentSHA256 = Self.sha256(retainedUpGroup.intentJSONRedacted)
        nativePredecessor = RuntimeInventoryOwnershipEvidence(
            resourceUUID: owner.resourceUUID, projectUUID: projectUUID, resourceGeneration: owner.resourceGeneration,
            projectGeneration: owner.projectGeneration, providerID: .appleContainerization, providerGeneration: owner.providerGeneration,
            fencingToken: owner.fencingToken
        )
        predecessorResourceIdentifier = owner.resourceIdentifier
        self.projectID = projectID
        guard matches(owner) else { throw ClusterAssignmentStateError.invalidBinding }
        try validate()
    }

    private struct PlanIdentity: Decodable {
        let command: String
        let planSHA256: String
        let manifestSHA256: String
    }

    private func validate() throws {
        try authorization.validate()
        let dispatch = authorization.dispatch
        guard UUID(uuidString: retainedUpGroupID) != nil, Authorization.validDigest(retainedUpIntentSHA256),
              (1...Self.maximumBytes / 2).contains(canonicalPlan.utf8.count),
              let plan = try? JSONDecoder().decode(PlanIdentity.self, from: Data(canonicalPlan.utf8)),
              plan.command == "update", plan.planSHA256 == authorization.planSHA256, plan.manifestSHA256 == authorization.manifestSHA256,
              nativePredecessor.resourceUUID == dispatch.previousResourceUUID.uuidString.lowercased(),
              nativePredecessor.projectUUID == dispatch.permit.assignment.projectUUID.uuidString.lowercased(),
              nativePredecessor.fencingToken == dispatch.permit.assignment.fencingToken.uuidString.lowercased(),
              nativePredecessorUUID != dispatch.previousResourceUUID else {
            throw ClusterAssignmentStateError.invalidBinding
        }
    }

    func matches(_ owner: OwnershipRecord) -> Bool {
        let target = authorization.dispatch.permit.target
        return owner.projectID == projectID && owner.resourceIdentifier == predecessorResourceIdentifier &&
            owner.clusterPlacement?.nodeUUID == target.nodeUUID && owner.clusterPlacement?.placementID == target.placementID &&
            owner.clusterPlacement?.epoch == target.placementEpoch &&
            owner.resourceUUID == nativePredecessor.resourceUUID && owner.resourceGeneration == nativePredecessor.resourceGeneration &&
            owner.projectResourceUUID == nativePredecessor.projectUUID && owner.projectGeneration == nativePredecessor.projectGeneration &&
            owner.providerGeneration == nativePredecessor.providerGeneration && owner.fencingToken == nativePredecessor.fencingToken &&
            RuntimeProviderBinding.stableID(for: owner.runtimeAdapter) == nativePredecessor.providerID
    }

    static let maximumBytes = 1 * 1_024 * 1_024
    static let action = "cluster.worker-rolling-update.prepared"

    static func rowID(assignmentUUID: UUID, placementID: UUID) -> String {
        HostwrightResourceUUID.legacy(kind: action, identifier: "\(assignmentUUID.uuidString.lowercased()):\(placementID.uuidString.lowercased())")
    }

    static func sha256(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func encode() throws -> Data {
        try validate()
        let bytes = try ControlPlaneCanonicalJSON.encode(self)
        guard bytes.count <= Self.maximumBytes else { throw ClusterAssignmentStateError.invalidBinding }
        return bytes
    }
}

package struct ClusterWorkerRolloutPreparationRepository: Sendable {
    typealias Preparation = ClusterWorkerRolloutPreparation
    let store: SQLiteStateStore

    package init(store: SQLiteStateStore) { self.store = store }

    package func load(
        _ authorization: ClusterWorkerRolloutPreparation.Authorization, assignment: ClusterAcceptedAssignment,
        authority: ClusterWorkerAssignmentAuthority, requireSession: @Sendable () throws -> Void
    ) throws -> ClusterWorkerRolloutPreparation? {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try requireCurrent(authorization, assignment: assignment, authority: authority, on: connection)
                let retained = try saved(authorization, on: connection)
                if let retained { try requireVerifiedUp(retained, on: connection) }
                try requireSession()
                return retained
            }
        }
    }

    package func record(
        _ prepared: ClusterWorkerRolloutPreparation, assignment: ClusterAcceptedAssignment,
        authority: ClusterWorkerAssignmentAuthority, requireSession: @Sendable () throws -> Void
    ) throws {
        let authorization = prepared.authorization
        let permit = authorization.dispatch.permit
        let payload = try prepared.encode()
        try store.withValidatedConnection { connection in
            try connection.transaction {
                try requireCurrent(authorization, assignment: assignment, authority: authority, on: connection)
                guard try connection.query("""
                    SELECT 1 FROM cluster_worker_disruption_receipts WHERE permit_uuid = ? AND expired_unopened_at_ms IS NOT NULL
                    """, bindings: [.text(permit.id.uuidString.lowercased())]).isEmpty else { throw ClusterDisruptionPermitError.stalePermit }
                try requireVerifiedUp(prepared, on: connection)
                _ = try requireOwner(prepared, assignment: assignment, on: connection)
                try requireSession()
                if let retained = try saved(authorization, on: connection) {
                    guard retained == prepared else { throw ClusterAssignmentStateError.conflictingReplay }
                    return
                }
                let now = Date()
                guard let timestamp = ClusterNodeRepository.milliseconds(now),
                      authorization.dispatch.authorizedAtMilliseconds <= timestamp,
                      timestamp < authorization.expiresAtMilliseconds else { throw ClusterDisruptionPermitError.stalePermit }
                let stamp = ISO8601DateFormatter().string(from: now)
                try connection.run("""
                    INSERT INTO operation_ledger (
                        id, created_at, updated_at, planned_action_type, project_id, status, idempotency_key, plan_hash, payload_json_redacted
                    ) VALUES (?, ?, ?, ?, ?, 'recorded', ?, ?, ?)
                    """, bindings: [
                        .text(Preparation.rowID(assignmentUUID: permit.assignment.assignmentUUID, placementID: permit.target.placementID)), .text(stamp), .text(stamp), .text(Preparation.action), .text(prepared.projectID),
                        .text(permit.id.uuidString.lowercased()), .text(authorization.planSHA256), .text(String(decoding: payload, as: UTF8.self))
                    ])
                try requireSession()
            }
        }
    }

    func requireOwner(
        _ prepared: Preparation, assignment: ClusterAcceptedAssignment, on connection: SQLiteConnection
    ) throws -> OwnershipRecord {
        let permit = prepared.authorization.dispatch.permit
        let owners = try ClusterOwnershipPlacement.containers(projectUUID: assignment.binding.projectUUID, nodeUUID: assignment.nodeUUID, on: connection)
        let matching = owners.filter {
            $0.clusterPlacement?.placementID == permit.target.placementID ||
                $0.resourceIdentifier == prepared.predecessorResourceIdentifier || $0.resourceUUID == prepared.nativePredecessor.resourceUUID
        }
        guard matching.count == 1, let owner = matching.first, prepared.matches(owner),
              try OwnershipAuthorityMetadata.decode(from: owner.metadataJSONRedacted)?.deletionTimestamp == nil else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        return owner
    }

    func requireCurrent(
        _ authorization: Preparation.Authorization, assignment: ClusterAcceptedAssignment, authority: ClusterWorkerAssignmentAuthority,
        on connection: SQLiteConnection
    ) throws {
        try authorization.validate()
        try authority.require(on: connection)
        try assignment.requireCurrent(on: connection)
        let permit = authorization.dispatch.permit
        let credential = try ClusterWorkerMembershipRepository(store: store).workerCredential(on: connection)
        guard permit.assignment == assignment.binding, permit.operationUUID == assignment.clusterOperationUUID,
              permit.target.nodeUUID == assignment.nodeUUID, assignment.nodeUUID == authority.nodeUUID,
              assignment.controlNodeUUID == authority.controlNodeUUID, authorization.serverSHA256 == credential.serverSHA256,
              let timestamp = ClusterNodeRepository.milliseconds(Date()), credential.expiresAtMilliseconds > timestamp else {
            throw ClusterAssignmentStateError.invalidAuthority
        }
    }

    func requireVerifiedUp(_ prepared: Preparation, on connection: SQLiteConnection) throws {
        let permit = prepared.authorization.dispatch.permit
        let group = prepared.retainedUpGroupID
        let rows = try connection.query("""
            SELECT intent_json_redacted FROM operation_groups
            WHERE id = (SELECT id FROM operation_groups WHERE group_idempotency_key = ?
                        ORDER BY updated_at DESC, created_at DESC, rowid DESC LIMIT 1)
                AND id = ? AND operation_id = ? AND project_id = ? AND group_kind = 'lifecycle-v1'
                AND planned_action_type = 'up' AND status = 'succeeded' AND checkpoint = 'verified' AND service_name IS NULL
                AND plan_hash = ? AND fencing_token = ? AND lock_owner IS NULL AND lock_expires_at IS NULL
                AND length(CAST(intent_json_redacted AS BLOB)) BETWEEN 1 AND 16777216
                AND NOT EXISTS (SELECT 1 FROM operation_group_steps WHERE group_id = ? AND direction = 'rollback')
            """, bindings: [
                .text(permit.assignment.nodePlanSHA256), .text(group), .text(permit.operationUUID.uuidString.lowercased()),
                .text(prepared.projectID), .text(permit.assignment.nodePlanSHA256),
                .text(permit.assignment.fencingToken.uuidString.lowercased()), .text(group)
            ])
        guard let intent = rows.first?.first ?? nil, Preparation.sha256(intent) == prepared.retainedUpIntentSHA256 else {
            throw ClusterAssignmentStateError.staleAssignment
        }
    }

    func saved(_ authorization: Preparation.Authorization, on connection: SQLiteConnection) throws -> Preparation? {
        let permit = authorization.dispatch.permit
        let rows = try connection.query("""
            SELECT planned_action_type, project_id, status, idempotency_key, plan_hash,
                CASE WHEN length(CAST(payload_json_redacted AS BLOB)) BETWEEN 1 AND ? THEN payload_json_redacted END
            FROM operation_ledger WHERE id = ?
            """, bindings: [.int(Preparation.maximumBytes), .text(Preparation.rowID(assignmentUUID: permit.assignment.assignmentUUID, placementID: permit.target.placementID))])
        guard let row = rows.first else { return nil }
        guard let payload = row[5], let retained = try? JSONDecoder().decode(Preparation.self, from: Data(payload.utf8)),
              retained.authorization == authorization,
              row == [Preparation.action, retained.projectID, "recorded", permit.id.uuidString.lowercased(), authorization.planSHA256, payload],
              try retained.encode() == Data(payload.utf8) else { throw ClusterAssignmentStateError.conflictingReplay }
        return retained
    }
}
