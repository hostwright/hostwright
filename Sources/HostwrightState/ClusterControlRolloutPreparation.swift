import Foundation
import HostwrightControlPlane

package struct ClusterControlRolloutPreparation: Codable, Equatable, Sendable {
    package let canonicalPlan: String
    package let nativePredecessorUUID: UUID
    package let retainedUpGroupID: String
    let retainedUpIntentSHA256: String
    let ownerID: String

    package init(
        canonicalPlan: String, nativePredecessorUUID: UUID, retainedUpGroup: OperationGroupRecord, owner: OwnershipRecord
    ) {
        self.canonicalPlan = canonicalPlan
        self.nativePredecessorUUID = nativePredecessorUUID
        retainedUpGroupID = retainedUpGroup.id
        retainedUpIntentSHA256 = ClusterWorkerRolloutPreparation.sha256(retainedUpGroup.intentJSONRedacted)
        ownerID = owner.id
    }

    package func sha256() throws -> String {
        ClusterWorkerRolloutPreparation.sha256(String(decoding: try ControlPlaneCanonicalJSON.encode(self), as: UTF8.self))
    }

    private struct PlanIdentity: Decodable {
        let command: String
        let planSHA256: String
        let manifestSHA256: String
    }

    func requireMatches(_ target: ClusterRollingUpdateApproval.Target, manifest: String) throws {
        guard nativePredecessorUUID != target.previousResourceUUID,
              (1...128 * 1024).contains(canonicalPlan.utf8.count),
              let plan = try? JSONDecoder().decode(PlanIdentity.self, from: Data(canonicalPlan.utf8)),
              plan.command == "update", plan.planSHA256 == target.workerPlanSHA256, plan.manifestSHA256 == manifest,
              try target.controlPreparationSHA256 == sha256() else {
            throw ClusterDisruptionPermitError.invalidScope
        }
    }

    @discardableResult
    func requireCurrent(
        _ target: ClusterRollingUpdateApproval.Target, operation: ClusterInitialUpJournal.Entry,
        placementID: UUID, on connection: SQLiteConnection
    ) throws -> OwnershipRecord {
        let binding = target.assignment
        let group = try connection.query("""
            SELECT intent_json_redacted FROM operation_groups
            WHERE id = ? AND operation_id = ? AND group_idempotency_key = ? AND plan_hash = ?
                AND fencing_token = ? AND group_kind = 'lifecycle-v1' AND planned_action_type = 'up'
                AND status = 'succeeded' AND checkpoint = 'verified' AND lock_owner IS NULL AND lock_expires_at IS NULL
            """, bindings: [.text(retainedUpGroupID), ClusterInitialUpJournal.key(operation.operationUUID),
                            .text(binding.nodePlanSHA256), .text(binding.nodePlanSHA256),
                            ClusterInitialUpJournal.key(binding.fencingToken)])
        let owners = try ClusterOwnershipPlacement.containers(projectUUID: operation.projectUUID,
            nodeUUID: target.placement.nodeUUID, on: connection).filter { $0.clusterPlacement?.placementID == placementID }
        guard let intent = group.first?.first ?? nil, ClusterWorkerRolloutPreparation.sha256(intent) == retainedUpIntentSHA256,
              owners.count == 1, let owner = owners.first, owner.id == ownerID,
              owner.resourceUUID == target.previousResourceUUID.uuidString.lowercased(),
              owner.clusterPlacement?.epoch == target.placement.epoch,
              owner.fencingToken == binding.fencingToken.uuidString.lowercased() else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        return owner
    }
}
