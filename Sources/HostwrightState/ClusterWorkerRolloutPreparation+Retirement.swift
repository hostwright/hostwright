import Foundation
import HostwrightControlPlane
import HostwrightCore
import HostwrightRuntime

extension ClusterWorkerRolloutPreparationRepository {
    package struct Retirement: Codable, Equatable, Sendable {
        package let candidate: Candidate
        package let predecessorResourceUUID: UUID
        package let retiredAtMilliseconds: Int64
    }

    private struct RetirementReceipt: Codable, Equatable {
        static let claimed = "cluster.worker-rolling-update.retirement-claimed"
        static let completed = "cluster.worker-rolling-update.retirement-completed"
        static let maximumBytes = 8_192

        let authorizationSHA256: String
        let candidate: Candidate
        let timestamp: Int64

        static func key(_ authorization: Preparation.Authorization) -> String {
            authorization.dispatch.permit.id.uuidString.lowercased()
        }

        static func id(_ action: String, authorization: Preparation.Authorization) -> String {
            HostwrightResourceUUID.legacy(kind: action, identifier: key(authorization))
        }
    }

    package func claimRetirement(
        _ candidate: Candidate, authorization: ClusterWorkerRolloutPreparation.Authorization, assignment: ClusterAcceptedAssignment,
        authority: ClusterWorkerAssignmentAuthority, inventory: RuntimeInventory, observedAt: Date, requireSession: @Sendable () throws -> Void
    ) throws {
        try store.withValidatedConnection { connection in
            try connection.transaction {
                let digest = try requireOpen(authorization, assignment: assignment, authority: authority, on: connection)
                let prepared = try requireSavedPreparation(authorization, digest: digest, candidate: candidate, on: connection)
                try requireRunningCandidate(candidate, inventory: inventory)
                if let previous = try retirementReceipt(RetirementReceipt.claimed, authorization: authorization, digest: digest, on: connection) {
                    guard previous.candidate == candidate else { throw ClusterAssignmentStateError.conflictingReplay }
                    try requireSession()
                    return
                }
                _ = try requireOwner(prepared, assignment: assignment, on: connection)
                let dispatch = authorization.dispatch
                let old = inventory.containers.filter {
                    $0.name == prepared.predecessorResourceIdentifier || $0.ownership?.resourceUUID == prepared.nativePredecessor.resourceUUID ||
                        UUID(uuidString: $0.runtimeID) == prepared.nativePredecessorUUID
                }
                guard old.count == 1, let predecessor = old.first,
                      predecessor.name == prepared.predecessorResourceIdentifier,
                      predecessor.ownership == prepared.nativePredecessor, predecessor.lifecycle == .stopped,
                      UUID(uuidString: predecessor.runtimeID) == prepared.nativePredecessorUUID,
                      let timestamp = Self.freshMillis(observedAt),
                      timestamp >= dispatch.authorizedAtMilliseconds, timestamp < authorization.expiresAtMilliseconds else {
                    throw ClusterDisruptionPermitError.invalidObservation
                }
                try requireSession()
                try insertRetirementReceipt(.init(authorizationSHA256: digest, candidate: candidate, timestamp: timestamp),
                    action: RetirementReceipt.claimed, authorization: authorization, on: connection)
                try requireSession()
            }
        }
    }

    package func completeRetirement(
        _ candidate: Candidate, authorization: ClusterWorkerRolloutPreparation.Authorization, assignment: ClusterAcceptedAssignment,
        authority: ClusterWorkerAssignmentAuthority, inventory: RuntimeInventory, ownershipMetadataJSON: String,
        observedAt: Date, requireSession: @Sendable () throws -> Void
    ) throws -> Retirement {
        try store.withValidatedConnection { connection in
            try connection.transaction {
                let digest = try requireOpen(authorization, assignment: assignment, authority: authority, on: connection)
                let prepared = try requireSavedPreparation(authorization, digest: digest, candidate: candidate, on: connection)
                let dispatch = authorization.dispatch
                guard let claim = try retirementReceipt(RetirementReceipt.claimed, authorization: authorization, digest: digest, on: connection),
                      claim.candidate == candidate, let timestamp = Self.freshMillis(observedAt),
                      timestamp >= claim.timestamp,
                      !inventory.containers.contains(where: {
                          $0.name == prepared.predecessorResourceIdentifier ||
                              $0.ownership?.resourceUUID == prepared.nativePredecessor.resourceUUID ||
                              UUID(uuidString: $0.runtimeID) == prepared.nativePredecessorUUID
                      }) else { throw ClusterDisruptionPermitError.completionUnverified }
                try requireRunningCandidate(candidate, inventory: inventory)
                if let prior = try retirementReceipt(RetirementReceipt.completed, authorization: authorization, digest: digest, on: connection) {
                    guard prior.candidate == candidate, prior.timestamp >= claim.timestamp else {
                        throw ClusterAssignmentStateError.conflictingReplay
                    }
                    try requirePromotedOwner(prepared, candidate: candidate, assignment: assignment, on: connection)
                    try requireSession()
                    return Retirement(candidate: candidate, predecessorResourceUUID: dispatch.previousResourceUUID, retiredAtMilliseconds: prior.timestamp)
                }

                let old = try requireOwner(prepared, assignment: assignment, on: connection)
                let owner = candidate.ownership
                guard let placement = old.clusterPlacement, owner.resourceGeneration > old.resourceGeneration,
                      owner.providerGeneration == old.providerGeneration, owner.projectGeneration == old.projectGeneration,
                      owner.fencingToken == old.fencingToken, owner.resourceUUID != old.resourceUUID else {
                    throw ClusterAssignmentStateError.invalidBinding
                }
                try Self.requirePromotedMetadata(ownershipMetadataJSON, prepared: prepared, candidate: candidate)
                let stamp = ISO8601DateFormatter().string(from: observedAt)
                let replacement = OwnershipRecord(id: HostwrightResourceUUID.legacy(kind: "cluster-worker-rollout-ownership", identifier: owner.resourceUUID),
                    resourceIdentifier: candidate.resourceIdentifier, resourceType: "container", projectID: old.projectID, serviceName: old.serviceName,
                    runtimeAdapter: old.runtimeAdapter, createdAt: stamp, observedAt: stamp, cleanupEligible: old.cleanupEligible,
                    metadataJSONRedacted: ownershipMetadataJSON, identityVersion: old.identityVersion, resourceUUID: owner.resourceUUID,
                    resourceGeneration: owner.resourceGeneration, projectResourceUUID: owner.projectUUID, projectGeneration: owner.projectGeneration,
                    providerGeneration: owner.providerGeneration, fencingToken: owner.fencingToken, clusterPlacement: placement).redacted()
                try requireSession()
                try connection.run("""
                    DELETE FROM ownership_records
                    WHERE id = ? AND resource_uuid = ? AND fencing_token = ? AND node_uuid = ? AND placement_id = ? AND placement_epoch = ?
                    """, bindings: [
                        .text(old.id), .text(old.resourceUUID), .text(old.fencingToken), .text(placement.nodeUUID.uuidString.lowercased()),
                        .text(placement.placementID.uuidString.lowercased()), .int64(placement.epoch)
                    ])
                guard try connection.query("SELECT changes()") == [["1"]] else { throw ClusterAssignmentStateError.staleAssignment }
                try OwnershipRepository.insert(replacement, on: connection)
                try placement.bind(to: replacement, on: connection)
                try insertRetirementReceipt(.init(authorizationSHA256: digest, candidate: candidate, timestamp: timestamp),
                    action: RetirementReceipt.completed, authorization: authorization, on: connection)
                try EventLedger.insertReplicaReplacement(dispatch.permit, timestamp: observedAt, on: connection)
                try requireSession()
                return Retirement(candidate: candidate, predecessorResourceUUID: dispatch.previousResourceUUID, retiredAtMilliseconds: timestamp)
            }
        }
    }

    package func promotedCandidate(
        for target: ClusterDependencyTarget, assignment: ClusterAcceptedAssignment, authority: ClusterWorkerAssignmentAuthority
    ) throws -> Candidate? {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try authority.require(on: connection)
                try assignment.requireCurrent(on: connection)
                guard target.projectUUID == assignment.binding.projectUUID, target.nodeUUID == assignment.nodeUUID,
                      target.assignmentGeneration == assignment.binding.generation else {
                    throw ClusterAssignmentStateError.invalidBinding
                }
                let rowID = Preparation.rowID(assignmentUUID: assignment.binding.assignmentUUID, placementID: target.placementID)
                guard let row = try connection.query("""
                    SELECT CASE WHEN length(CAST(payload_json_redacted AS BLOB)) BETWEEN 1 AND ? THEN payload_json_redacted END
                    FROM operation_ledger WHERE id = ?
                    """, bindings: [.int(Preparation.maximumBytes), .text(rowID)]).first else { return nil }
                guard let payload = row[0], let prepared = try? JSONDecoder().decode(Preparation.self, from: Data(payload.utf8)),
                      try prepared.encode() == Data(payload.utf8) else { throw ClusterAssignmentStateError.conflictingReplay }
                let authorization = prepared.authorization
                let permit = authorization.dispatch.permit
                guard permit.assignment == assignment.binding, permit.operationUUID == assignment.clusterOperationUUID,
                      permit.target == target, try saved(authorization, on: connection) == prepared else {
                    throw ClusterAssignmentStateError.conflictingReplay
                }
                let digest = try authorization.receiptSHA256()
                guard let receipt = try retirementReceipt(RetirementReceipt.completed, authorization: authorization, digest: digest, on: connection) else {
                    return nil
                }
                guard let claimed = try retirementReceipt(RetirementReceipt.claimed, authorization: authorization, digest: digest, on: connection),
                      claimed.candidate == receipt.candidate, receipt.timestamp >= claimed.timestamp,
                      try candidateReceipt(authorization, digest: digest, on: connection)?.candidate == receipt.candidate else {
                    throw ClusterAssignmentStateError.conflictingReplay
                }
                try requireVerifiedUp(prepared, on: connection)
                try requirePromotedOwner(prepared, candidate: receipt.candidate, assignment: assignment, on: connection)
                return receipt.candidate
            }
        }
    }

    private static func freshMillis(_ observedAt: Date) -> Int64? {
        guard let observed = ClusterNodeRepository.milliseconds(observedAt),
              let now = ClusterNodeRepository.milliseconds(Date()),
              observed <= now, now - observed <= ClusterDependencyFactRepository.maximumReadyAgeMilliseconds else { return nil }
        return observed
    }

    private static func requirePromotedMetadata(_ json: String, prepared: Preparation, candidate: Candidate) throws {
        struct SealedPlan: Decodable {
            struct Node: Decodable {
                let action: String
                let resourceUUID: String
                let desiredSpecificationJSONRedacted: String
            }
            let capabilitySHA256: String
            let nodes: [Node]
        }
        struct Metadata: Decodable {
            let schemaVersion: Int
            let healthy: Bool
            let desiredSpecificationJSONRedacted: String
            let capabilitySHA256: String
            let planSHA256: String
        }
        guard (1...131_072).contains(json.utf8.count),
              let metadata = try? JSONDecoder().decode(Metadata.self, from: Data(json.utf8)),
              let sealed = try? JSONDecoder().decode(SealedPlan.self, from: Data(prepared.canonicalPlan.utf8)),
              metadata.schemaVersion == 1, metadata.healthy, metadata.planSHA256 == prepared.authorization.planSHA256,
              metadata.capabilitySHA256 == sealed.capabilitySHA256,
              sealed.nodes.contains(where: {
                  $0.action == "create" && $0.resourceUUID == candidate.ownership.resourceUUID &&
                      $0.desiredSpecificationJSONRedacted == metadata.desiredSpecificationJSONRedacted
              }),
              try OwnershipAuthorityMetadata.decode(from: json) == nil else { throw ClusterAssignmentStateError.invalidBinding }
    }

    private func requirePromotedOwner(
        _ prepared: Preparation, candidate: Candidate, assignment: ClusterAcceptedAssignment, on connection: SQLiteConnection
    ) throws {
        let target = prepared.authorization.dispatch.permit.target
        let owners = try ClusterOwnershipPlacement.containers(projectUUID: assignment.binding.projectUUID,
                                                               nodeUUID: assignment.nodeUUID, on: connection)
        let matching = owners.filter { $0.clusterPlacement?.placementID == target.placementID }
        let owner = candidate.ownership
        guard matching.count == 1, let retained = matching.first, retained.clusterPlacement?.epoch == target.placementEpoch,
              retained.resourceIdentifier == candidate.resourceIdentifier, retained.resourceUUID == owner.resourceUUID,
              retained.resourceGeneration == owner.resourceGeneration, retained.projectResourceUUID == owner.projectUUID,
              retained.projectGeneration == owner.projectGeneration, retained.providerGeneration == owner.providerGeneration,
              retained.fencingToken == owner.fencingToken, RuntimeProviderBinding.stableID(for: retained.runtimeAdapter) == owner.providerID else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        try Self.requirePromotedMetadata(retained.metadataJSONRedacted, prepared: prepared, candidate: candidate)
    }

    private func requireSavedPreparation(
        _ authorization: Preparation.Authorization, digest: String, candidate: Candidate, on connection: SQLiteConnection
    ) throws -> Preparation {
        guard let prepared = try saved(authorization, on: connection),
              try candidateReceipt(authorization, digest: digest, on: connection)?.candidate == candidate else {
            throw ClusterDisruptionPermitError.stalePermit
        }
        return prepared
    }

    private func requireRunningCandidate(_ candidate: Candidate, inventory: RuntimeInventory) throws {
        guard inventory.authority == .appleContainerizationRuntimeList else { throw ClusterDisruptionPermitError.invalidObservation }
        let matches = inventory.containers.filter {
            $0.name == candidate.resourceIdentifier || $0.ownership?.resourceUUID == candidate.ownership.resourceUUID ||
                UUID(uuidString: $0.runtimeID) == candidate.instanceUUID
        }
        guard matches.count == 1, let running = matches.first, running.name == candidate.resourceIdentifier,
              running.ownership == candidate.ownership, UUID(uuidString: running.runtimeID) == candidate.instanceUUID,
              running.lifecycle == .running, running.health.state != .unhealthy else {
            throw ClusterDisruptionPermitError.completionUnverified
        }
    }

    private func retirementReceipt(
        _ action: String, authorization: Preparation.Authorization, digest: String, on connection: SQLiteConnection
    ) throws -> RetirementReceipt? {
        guard let row = try connection.query("""
            SELECT planned_action_type, status, idempotency_key, plan_hash,
                CASE WHEN length(CAST(payload_json_redacted AS BLOB)) BETWEEN 1 AND ? THEN payload_json_redacted END
            FROM operation_ledger WHERE id = ?
            """, bindings: [.int(RetirementReceipt.maximumBytes), .text(RetirementReceipt.id(action, authorization: authorization))]).first else { return nil }
        guard let payload = row[4], row == [action, "recorded", RetirementReceipt.key(authorization), authorization.planSHA256, payload],
              let receipt = try? JSONDecoder().decode(RetirementReceipt.self, from: Data(payload.utf8)),
              try ControlPlaneCanonicalJSON.encode(receipt) == Data(payload.utf8), receipt.authorizationSHA256 == digest else {
            throw ClusterAssignmentStateError.conflictingReplay
        }
        return receipt
    }

    private func insertRetirementReceipt(
        _ receipt: RetirementReceipt, action: String, authorization: Preparation.Authorization, on connection: SQLiteConnection
    ) throws {
        let bytes = try ControlPlaneCanonicalJSON.encode(receipt)
        guard bytes.count <= RetirementReceipt.maximumBytes else { throw ClusterAssignmentStateError.invalidBinding }
        let stamp = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: Double(receipt.timestamp) / 1_000))
        try connection.run("""
            INSERT INTO operation_ledger (id, created_at, updated_at, planned_action_type, status, idempotency_key, plan_hash, payload_json_redacted)
            VALUES (?, ?, ?, ?, 'recorded', ?, ?, ?)
            """, bindings: [
                .text(RetirementReceipt.id(action, authorization: authorization)), .text(stamp), .text(stamp), .text(action),
                .text(RetirementReceipt.key(authorization)), .text(authorization.planSHA256), .text(String(decoding: bytes, as: UTF8.self))
            ])
    }
}
