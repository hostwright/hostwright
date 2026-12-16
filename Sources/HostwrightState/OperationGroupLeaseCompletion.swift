import Foundation

extension OperationGroupRepository {
    public func finishExactLease(
        groupID: String,
        expectedFencingToken: String,
        expectedLockOwner: String,
        expectedLockExpiresAt: String,
        status: OperationGroupStatus,
        checkpoint: String,
        manualRecoveryHintRedacted: String,
        updatedAt: String,
        metadataJSONRedacted: String,
        clusterAssignmentNode: UUID? = nil
    ) throws {
        try finishLeaseTransaction(
            groupID: groupID, expectedFencingToken: expectedFencingToken,
            expectedLockOwner: expectedLockOwner, expectedLockExpiresAt: expectedLockExpiresAt,
            status: status, checkpoint: checkpoint, manualRecoveryHintRedacted: manualRecoveryHintRedacted,
            updatedAt: updatedAt, metadataJSONRedacted: metadataJSONRedacted,
            clusterAssignmentNode: clusterAssignmentNode
        ) { _ in }
    }

    /// Retire the released DNS record and its create lease together. A missing
    /// record alone cannot prove that the runtime and helper were removed.
    package func finishCompensatedDNSCreate(
        group: OperationGroupRecord, deleted: ProjectDNSStateRecord, updatedAt: String
    ) throws {
        guard group.groupKind == "project-dns", group.plannedActionType == "create",
              group.status == .active, group.id == deleted.operationGroupID,
              group.fencingToken == deleted.fencingToken,
              deleted.lifecycleState == .deleted, deleted.finalizerState == .released,
              let owner = group.lockOwner, let expiry = group.lockExpiresAt else {
            throw StateStoreError.invalidRecord("DNS compensation requires the active create lease.")
        }
        try finishLeaseTransaction(
            groupID: group.id, expectedFencingToken: group.fencingToken,
            expectedLockOwner: owner, expectedLockExpiresAt: expiry,
            status: .failed, checkpoint: "create-compensated",
            manualRecoveryHintRedacted: "DNS creation was rolled back. Retry with a fresh generation.",
            updatedAt: updatedAt, metadataJSONRedacted: #"{"resource":"project-dns","result":"compensated"}"#
        ) { connection in
            let rows = try connection.query(
                """
                DELETE FROM network_dns_instances
                WHERE id = ? AND generation = ? AND fencing_token = ? AND operation_group_id = ?
                  AND lifecycle_state = 'deleted' AND finalizer_state = 'released'
                  AND EXISTS (SELECT 1 FROM operation_groups
                              WHERE id = ? AND group_kind = 'project-dns' AND planned_action_type = 'create')
                RETURNING id
                """,
                bindings: [.text(deleted.id), .int64(deleted.generation), .text(group.fencingToken),
                           .text(group.id), .text(group.id)]
            )
            guard rows.count == 1 else {
                throw StateStoreError.invalidRecord("DNS compensation lost its exact released record.")
            }
        }
    }
}
