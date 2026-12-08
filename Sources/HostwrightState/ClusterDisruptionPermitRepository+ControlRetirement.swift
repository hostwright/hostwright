import Foundation
import HostwrightCore
import HostwrightRuntime

extension ClusterDisruptionPermitRepository {
    package func retireControlCandidate(
        _ candidate: ClusterWorkerRolloutPreparationRepository.Candidate, wave: AuthorizedWave, dispatch: ClusterDisruptionDispatch,
        operation: ClusterInitialUpJournal.Entry, authority: ClusterWorkerRemovalAuthority, inventory: RuntimeInventory,
        now: Date, promotedMetadata: String? = nil
    ) throws {
        try withScope(operation, authority: authority, now: now) { scope, timestamp, connection in
            let local = try controlStopContext(wave: wave, dispatch: dispatch, scope: scope, authority: authority, timestamp: timestamp,
                                               rows: rows(in: scope, on: connection), on: connection)
            let digest = try wave.approval.sha256()
            guard try storedControlCandidate(dispatch, digest: digest, on: connection) == candidate,
                  inventory.authority == .appleContainerizationRuntimeList, let placement = local.owner.clusterPlacement else {
                throw ClusterDisruptionPermitError.completionUnverified
            }
            let matches = inventory.containers.filter {
                $0.name == candidate.resourceIdentifier || $0.ownership?.resourceUUID == candidate.ownership.resourceUUID ||
                    UUID(uuidString: $0.runtimeID) == candidate.instanceUUID
            }
            guard matches.count == 1, let running = matches.first, running.name == candidate.resourceIdentifier,
                  running.ownership == candidate.ownership, UUID(uuidString: running.runtimeID) == candidate.instanceUUID,
                  running.lifecycle == .running,
                  (running.health.availability == .available && running.health.state == .healthy) ||
                      ([.notConfigured, .unsupported].contains(running.health.availability) && running.health.state == nil) else {
                throw ClusterDisruptionPermitError.completionUnverified
            }
            let old = local.owner
            let predecessor = inventory.containers.filter {
                $0.name == old.resourceIdentifier || $0.ownership?.resourceUUID == old.resourceUUID ||
                    UUID(uuidString: $0.runtimeID) == local.preparation.nativePredecessorUUID
            }
            let action = "cluster.control-rollout.retirement-claimed"
            let permit = dispatch.permit.id.uuidString.lowercased()
            let id = HostwrightResourceUUID.legacy(kind: action, identifier: permit)
            let claim = try connection.query("""
                SELECT planned_action_type, status, idempotency_key, plan_hash, payload_json_redacted
                FROM operation_ledger WHERE id = ?
                """, bindings: [.text(id)]).first
            if let claim {
                guard claim == [action, "recorded", permit, digest, candidate.instanceUUID.uuidString.lowercased()] else {
                    throw ClusterAssignmentStateError.conflictingReplay
                }
            }
            let stamp = ISO8601DateFormatter().string(from: now)
            guard let promotedMetadata else {
                if claim != nil { return }
                let ownership = RuntimeInventoryOwnershipEvidence(resourceUUID: old.resourceUUID, projectUUID: operation.projectUUID.uuidString.lowercased(),
                    resourceGeneration: old.resourceGeneration, projectGeneration: old.projectGeneration, providerID: .appleContainerization,
                    providerGeneration: old.providerGeneration, fencingToken: old.fencingToken)
                guard timestamp < wave.expiresAtMilliseconds, predecessor.count == 1, let native = predecessor.first,
                      native.name == old.resourceIdentifier, native.ownership == ownership, native.lifecycle == .stopped,
                      UUID(uuidString: native.runtimeID) == local.preparation.nativePredecessorUUID else {
                    throw ClusterDisruptionPermitError.completionUnverified
                }
                try connection.run("""
                    INSERT INTO operation_ledger (id, created_at, updated_at, planned_action_type, status, idempotency_key,
                        plan_hash, payload_json_redacted) VALUES (?, ?, ?, ?, 'recorded', ?, ?, ?)
                    """, bindings: [.text(id), .text(stamp), .text(stamp), .text(action), .text(permit), .text(digest),
                                    .text(candidate.instanceUUID.uuidString.lowercased())])
                return
            }
            guard claim != nil, predecessor.isEmpty else { throw ClusterDisruptionPermitError.completionUnverified }
            let owner = candidate.ownership
            let replacement = OwnershipRecord(
                id: HostwrightResourceUUID.legacy(kind: "cluster-control-rollout-ownership", identifier: owner.resourceUUID),
                resourceIdentifier: candidate.resourceIdentifier, resourceType: "container", projectID: old.projectID, serviceName: old.serviceName,
                runtimeAdapter: old.runtimeAdapter, createdAt: stamp, observedAt: stamp, cleanupEligible: old.cleanupEligible,
                metadataJSONRedacted: promotedMetadata, identityVersion: old.identityVersion, resourceUUID: owner.resourceUUID,
                resourceGeneration: owner.resourceGeneration, projectResourceUUID: owner.projectUUID, projectGeneration: owner.projectGeneration,
                providerGeneration: owner.providerGeneration, fencingToken: owner.fencingToken, clusterPlacement: placement).redacted()
            try connection.run("""
                DELETE FROM ownership_records
                WHERE id = ? AND resource_uuid = ? AND fencing_token = ? AND placement_id = ? AND placement_epoch = ?
                """, bindings: [.text(old.id), .text(old.resourceUUID), .text(old.fencingToken), key(placement.placementID), .int64(placement.epoch)])
            try requireChanged(on: connection)
            try OwnershipRepository.insert(replacement, on: connection)
            try placement.bind(to: replacement, on: connection)
            try connection.run("""
                UPDATE cluster_disruption_permits SET completed_at_ms = ? WHERE permit_uuid = ? AND completed_at_ms IS NULL
                """, bindings: [.int64(timestamp), key(dispatch.permit.id)])
            try requireChanged(on: connection)
            try EventLedger.insertReplicaReplacement(dispatch.permit, timestamp: now, on: connection)
        }
    }

    package func promotedControlCandidate(
        for target: ClusterDependencyTarget, operation: UUID, authority: ClusterWorkerRemovalAuthority, now: Date
    ) throws -> ClusterWorkerRolloutPreparationRepository.Candidate? {
        guard target.nodeUUID == authority.controlNodeUUID, let timestamp = ClusterNodeRepository.milliseconds(now) else { return nil }
        return try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try ClusterInitialUpJournal.requireAuthority(authority, on: connection)
                guard let entry = try ClusterInitialUpJournal.load(project: target.projectUUID, on: connection),
                      entry.operationUUID == operation, entry.options.matches(authority),
                      entry.outcomes.values.allSatisfy({ $0.status == .executed }) else { return nil }
                let scope = try Scope(entry)
                let current = try rows(in: scope, on: connection)
                guard let dispatch = current.first(where: { $0.completed && $0.permit.target == target })?.dispatch else { return nil }
                try requireCurrentGeneration(target, on: connection)
                let digests = try connection.query("""
                    SELECT plan_hash FROM operation_ledger
                    WHERE planned_action_type = ? AND status = 'recorded' AND idempotency_key = ? LIMIT 2
                    """, bindings: [.text("cluster.control-rollout.candidate-created"), key(dispatch.permit.id)])
                guard digests.count == 1, let digest = digests.first?.first ?? nil,
                      let wave = try loadWave(digest, scope: scope, rows: current, timestamp: timestamp, on: connection),
                      wave.targets.contains(where: { $0.dispatch == dispatch && $0.controlPreparation != nil }),
                      let candidate = try storedControlCandidate(dispatch, digest: digest, on: connection) else {
                    throw ClusterDisruptionPermitError.completionUnverified
                }
                let owners = try ClusterOwnershipPlacement.containers(projectUUID: target.projectUUID, nodeUUID: target.nodeUUID, on: connection)
                    .filter { $0.clusterPlacement?.placementID == target.placementID }
                let witness = candidate.ownership
                guard owners.count == 1, let owner = owners.first, owner.resourceIdentifier == candidate.resourceIdentifier,
                      owner.resourceUUID == witness.resourceUUID, owner.fencingToken == witness.fencingToken,
                      owner.clusterPlacement?.epoch == target.placementEpoch, owner.resourceGeneration == witness.resourceGeneration,
                      owner.providerGeneration == witness.providerGeneration, owner.projectGeneration == witness.projectGeneration,
                      owner.projectResourceUUID == witness.projectUUID,
                      RuntimeProviderBinding.stableID(for: owner.runtimeAdapter) == witness.providerID else {
                    throw ClusterAssignmentStateError.staleAssignment
                }
                return candidate
            }
        }
    }
}
