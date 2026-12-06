import Foundation
import HostwrightCore
import HostwrightRuntime

extension ClusterWorkerRolloutPreparationRepository {
    package enum Claim: Equatable, Sendable {
        case opened(atMilliseconds: Int64)
        case expiredUnopened(atMilliseconds: Int64)
    }

    package struct UnopenedExpiry: Codable, Equatable, Sendable {
        package let permitUUID: UUID
        package let authorizationSHA256: String
        package let recordedAtMilliseconds: Int64

        package func requireMatches(_ authorization: ClusterWorkerRolloutPreparation.Authorization) throws {
            guard permitUUID == authorization.dispatch.permit.id,
                  authorizationSHA256 == (try authorization.receiptSHA256()),
                  recordedAtMilliseconds >= authorization.expiresAtMilliseconds else {
                throw ClusterDisruptionPermitError.stalePermit
            }
        }
    }

    package func expiredUnopened(
        _ authorization: ClusterWorkerRolloutPreparation.Authorization, assignment: ClusterAcceptedAssignment,
        authority: ClusterWorkerAssignmentAuthority, now: Date, requireSession: @Sendable () throws -> Void
    ) throws -> UnopenedExpiry? {
        guard let timestamp = ClusterNodeRepository.milliseconds(now) else { throw ClusterDisruptionPermitError.invalidObservation }
        guard timestamp >= authorization.expiresAtMilliseconds else { return nil }
        let dispatch = authorization.dispatch
        let permit = dispatch.permit
        let key = permit.id.uuidString.lowercased()
        let binding = permit.assignment.assignmentUUID.uuidString.lowercased()
        let placement = permit.target.placementID.uuidString.lowercased()
        let previous = dispatch.previousResourceUUID.uuidString.lowercased()
        let seal = try authorization.receiptSHA256()
        return try store.withValidatedConnection { connection in
            try connection.transaction {
                try requireSession()
                try requireCurrent(authorization, assignment: assignment, authority: authority, on: connection)
                let placements = try JSONDecoder().decode(
                    StoredPlacementMap.self, from: Data(assignment.inputs.canonicalPlacementMapJSON.utf8))
                guard placements.projectUUID == permit.target.projectUUID, placements.replicas.contains(where: { replica in
                    replica.nodeUUID == assignment.nodeUUID && replica.epoch == permit.target.placementEpoch &&
                        ClusterOwnershipPlacement.identifier(projectUUID: placements.projectUUID, service: replica.serviceName,
                            replicaIndex: replica.replicaIndex, nodeUUID: replica.nodeUUID, epoch: replica.epoch) == placement
                }) else { throw ClusterAssignmentStateError.invalidBinding }

                if let row = try connection.query("""
                    SELECT assignment_uuid, placement_id, mode, dispatch_sha256, previous_resource_uuid,
                           opened_at_ms, expired_unopened_at_ms FROM cluster_worker_disruption_receipts WHERE permit_uuid = ?
                    """, bindings: [.text(key)]).first {
                    guard Array(row.prefix(5)) == [binding, placement, "rollout", seal, previous] else {
                        throw ClusterAssignmentStateError.conflictingReplay
                    }
                    guard row[5] == nil else { return nil }
                    guard let expiredAt = row[6].flatMap(Int64.init),
                          (authorization.expiresAtMilliseconds...timestamp).contains(expiredAt) else {
                        throw ClusterAssignmentStateError.conflictingReplay
                    }
                    try retireUnopenedPreparation(authorization, on: connection)
                    try requireSession()
                    return .init(permitUUID: permit.id, authorizationSHA256: seal, recordedAtMilliseconds: expiredAt)
                }

                try connection.run("""
                    INSERT INTO cluster_worker_disruption_receipts (
                        permit_uuid, assignment_uuid, placement_id, mode, dispatch_sha256, previous_resource_uuid, expired_unopened_at_ms
                    ) VALUES (?, ?, ?, 'rollout', ?, ?, ?)
                    """, bindings: [.text(key), .text(binding), .text(placement), .text(seal), .text(previous), .int64(timestamp)])
                try retireUnopenedPreparation(authorization, on: connection)
                try requireSession()
                return .init(permitUUID: permit.id, authorizationSHA256: seal, recordedAtMilliseconds: timestamp)
            }
        }
    }

    private func retireUnopenedPreparation(_ authorization: Preparation.Authorization, on connection: SQLiteConnection) throws {
        let permit = authorization.dispatch.permit
        let key = permit.id.uuidString.lowercased()
        let stamp = ISO8601DateFormatter().string(from: Date())
        try connection.run("""
            UPDATE operation_ledger SET id = ?, status = 'abandoned', updated_at = ?
            WHERE id = ? AND idempotency_key = ? AND planned_action_type = ? AND plan_hash = ? AND status = 'recorded'
            """, bindings: [
                .text(HostwrightResourceUUID.legacy(kind: Preparation.action, identifier: key)), .text(stamp),
                .text(Preparation.rowID(assignmentUUID: permit.assignment.assignmentUUID, placementID: permit.target.placementID)),
                .text(key), .text(Preparation.action), .text(authorization.planSHA256)
            ])
    }

    package func wasOpened(
        _ authorization: ClusterWorkerRolloutPreparation.Authorization, assignment: ClusterAcceptedAssignment, authority: ClusterWorkerAssignmentAuthority,
        requireSession: @Sendable () throws -> Void
    ) throws -> Bool {
        let dispatch = authorization.dispatch
        let permit = dispatch.permit
        return try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try requireCurrent(authorization, assignment: assignment, authority: authority, on: connection)
                let row = try connection.query("""
                    SELECT opened_at_ms FROM cluster_worker_disruption_receipts
                    WHERE permit_uuid = ? AND assignment_uuid = ? AND placement_id = ? AND mode = 'rollout'
                        AND dispatch_sha256 = ? AND previous_resource_uuid = ? AND expired_unopened_at_ms IS NULL
                    """, bindings: [
                        .text(permit.id.uuidString.lowercased()), .text(permit.assignment.assignmentUUID.uuidString.lowercased()),
                        .text(permit.target.placementID.uuidString.lowercased()), .text(try authorization.receiptSHA256()),
                        .text(dispatch.previousResourceUUID.uuidString.lowercased())
                    ]).first
                try requireSession()
                guard let openedAt = row?.first.flatMap({ $0 }).flatMap(Int64.init) else { return false }
                return (dispatch.authorizedAtMilliseconds..<authorization.expiresAtMilliseconds).contains(openedAt)
            }
        }
    }

    package func claim(
        _ authorization: ClusterWorkerRolloutPreparation.Authorization, assignment: ClusterAcceptedAssignment,
        authority: ClusterWorkerAssignmentAuthority, inventory: RuntimeInventory?, now: Date,
        requireSession: @Sendable () throws -> Void
    ) throws -> Claim {
        let dispatch = authorization.dispatch
        let permit = dispatch.permit
        let key = permit.id.uuidString.lowercased()
        let binding = permit.assignment.assignmentUUID.uuidString.lowercased()
        let placement = permit.target.placementID.uuidString.lowercased()
        let previous = dispatch.previousResourceUUID.uuidString.lowercased()
        let seal = try authorization.receiptSHA256()
        guard let timestamp = ClusterNodeRepository.milliseconds(now),
              timestamp >= dispatch.authorizedAtMilliseconds else { throw ClusterDisruptionPermitError.stalePermit }
        return try store.withValidatedConnection { connection in
            try connection.transaction {
                try requireSession()
                try requireCurrent(authorization, assignment: assignment, authority: authority, on: connection)
                guard let preparation = try saved(authorization, on: connection) else { throw ClusterDisruptionPermitError.stalePermit }
                try requireVerifiedUp(preparation, on: connection)

                if let row = try connection.query("""
                    SELECT assignment_uuid, placement_id, mode, dispatch_sha256, previous_resource_uuid,
                           opened_at_ms, expired_unopened_at_ms FROM cluster_worker_disruption_receipts WHERE permit_uuid = ?
                    """, bindings: [.text(key)]).first {
                    guard Array(row.prefix(5)) == [binding, placement, "rollout", seal, previous] else {
                        throw ClusterAssignmentStateError.conflictingReplay
                    }
                    try requireSession()
                    if let openedAt = row[5].flatMap(Int64.init), row[6] == nil,
                       (dispatch.authorizedAtMilliseconds..<authorization.expiresAtMilliseconds).contains(openedAt), openedAt <= timestamp {
                        return .opened(atMilliseconds: openedAt)
                    }
                    if let expiredAt = row[6].flatMap(Int64.init), row[5] == nil,
                       expiredAt >= authorization.expiresAtMilliseconds, expiredAt <= timestamp {
                        return .expiredUnopened(atMilliseconds: expiredAt)
                    }
                    throw ClusterAssignmentStateError.conflictingReplay
                }

                let expired = timestamp >= authorization.expiresAtMilliseconds
                if !expired {
                    try requireExactPredecessor(preparation, assignment: assignment, inventory: inventory, on: connection)
                }
                try requireSession()
                try connection.run("""
                    INSERT INTO cluster_worker_disruption_receipts (
                        permit_uuid, assignment_uuid, placement_id, mode, dispatch_sha256, previous_resource_uuid,
                        opened_at_ms, expired_unopened_at_ms
                    ) VALUES (?, ?, ?, 'rollout', ?, ?, ?, ?)
                    """, bindings: [
                        .text(key), .text(binding), .text(placement), .text(seal), .text(previous),
                        expired ? .null : .int64(timestamp), expired ? .int64(timestamp) : .null
                    ])
                try requireSession()
                return expired ? .expiredUnopened(atMilliseconds: timestamp) : .opened(atMilliseconds: timestamp)
            }
        }
    }

    private func requireExactPredecessor(
        _ preparation: ClusterWorkerRolloutPreparation, assignment: ClusterAcceptedAssignment, inventory: RuntimeInventory?, on connection: SQLiteConnection
    ) throws {
        let owned = try requireOwner(preparation, assignment: assignment, on: connection)
        guard let inventory, inventory.authority == .appleContainerizationRuntimeList else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        let live = inventory.containers.filter {
            $0.name == owned.resourceIdentifier || $0.ownership?.resourceUUID == owned.resourceUUID ||
                UUID(uuidString: $0.runtimeID) == preparation.nativePredecessorUUID
        }
        guard live.count == 1, let native = live.first, native.name == owned.resourceIdentifier, native.lifecycle == .running,
              UUID(uuidString: native.runtimeID) == preparation.nativePredecessorUUID,
              native.ownership == preparation.nativePredecessor else {
            throw ClusterAssignmentStateError.staleAssignment
        }
    }
}
