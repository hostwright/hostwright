import Crypto
import Foundation
import HostwrightControlPlane
import HostwrightCore
import HostwrightManifest

extension ClusterDisruptionPermitRepository {
    static func requireControlBudgetPeer(_ operation: ClusterInitialUpJournal.Entry, observing: UUID?, on connection: SQLiteConnection) throws {
        let map = try JSONDecoder().decode(StoredPlacementMap.self, from: Data(operation.inputs.canonicalPlacementMapJSON.utf8))
        let placements = Set(map.replicas.map {
            ClusterOwnershipPlacement.identifier(projectUUID: map.projectUUID, service: $0.serviceName, replicaIndex: $0.replicaIndex,
                nodeUUID: $0.nodeUUID, epoch: $0.epoch)
        })
        let unsettled = try connection.query("""
            SELECT p.cluster_operation_uuid, p.placement_id, p.mode, p.dispatched_at_ms
            FROM cluster_disruption_permits p JOIN cluster_operation_groups o USING (cluster_operation_uuid)
            WHERE o.project_uuid = ? AND p.completed_at_ms IS NULL
            """, bindings: [ClusterInitialUpJournal.key(operation.projectUUID)])
        guard unsettled.allSatisfy({ row in
            row[0] == operation.operationUUID.uuidString.lowercased() && row[1].map(placements.contains) == true
                && row[1] != observing?.uuidString.lowercased()
                && row[2] == "rollout" && row[3] != nil
        }) else { throw ClusterAssignmentStateError.staleAssignment }
    }

    package struct AuthorizedWave: Codable, Equatable, Sendable {
        package struct Target: Codable, Equatable, Sendable {
            package let dispatch: ClusterDisruptionDispatch
            package let observation: ClusterDependencyFact
            package let controlPreparation: ClusterControlRolloutPreparation?

            package init(
                dispatch: ClusterDisruptionDispatch, observation: ClusterDependencyFact,
                controlPreparation: ClusterControlRolloutPreparation? = nil
            ) {
                self.dispatch = dispatch
                self.observation = observation
                self.controlPreparation = controlPreparation
            }
        }

        package let approval: ClusterRollingUpdateApproval
        package let targets: [Target]
        package var dispatches: [ClusterDisruptionDispatch] { targets.map(\.dispatch) }
        package let expiresAtMilliseconds: Int64

        static let action = "cluster.rolling-update.wave-activated"
        fileprivate static let maximumBytes = 256 * 1_024

        static func id(_ approval: String) -> String {
            HostwrightResourceUUID.legacy(kind: action, identifier: approval)
        }

        fileprivate static func permitID(_ approval: String, placement: UUID) -> UUID? {
            UUID(uuidString: HostwrightResourceUUID.legacy(
                kind: "cluster.rolling-update.wave-permit", identifier: "\(approval):\(placement.uuidString.lowercased())"
            ))
        }
    }

    package func authorizedWave(
        _ confirmation: String, operation: ClusterInitialUpJournal.Entry, authority: ClusterWorkerRemovalAuthority, now: Date
    ) throws -> AuthorizedWave? {
        guard confirmation.wholeMatch(of: /[0-9a-f]{64}/) != nil else { throw ClusterDisruptionPermitError.invalidScope }
        return try withScope(operation, authority: authority, now: now, readOnly: true) { scope, timestamp, connection in
            let current = try rows(in: scope, on: connection)
            guard let wave = try loadWave(confirmation, scope: scope, rows: current, timestamp: timestamp, on: connection) else { return nil }
            try wave.approval.requireScope(operation, authority: authority)
            try ClusterInitialUpJournal.requireCurrentOperator(wave.approval.subjectID, generation: wave.approval.operatorGeneration, on: connection)
            return wave
        }
    }

    package func completedReplacements(
        desiredManifestSHA256: String, operation: ClusterInitialUpJournal.Entry, authority: ClusterWorkerRemovalAuthority, now: Date
    ) throws -> [UUID: UUID] {
        try withScope(operation, authority: authority, now: now, readOnly: true) { scope, timestamp, connection in
            let current = try rows(in: scope, on: connection)
            let saved = try connection.query("""
                SELECT plan_hash FROM operation_ledger
                WHERE planned_action_type = ? AND idempotency_key = ? AND status = 'recorded' LIMIT ?
                """, bindings: [.text(AuthorizedWave.action), key(operation.operationUUID), .int(scope.placements.count + 1)])
            guard saved.count <= scope.placements.count else { throw ClusterDisruptionPermitError.invalidScope }
            var verified: [UUID: UUID] = [:]
            for row in saved {
                guard let digest = row[0], let wave = try loadWave(digest, scope: scope, rows: current, timestamp: timestamp, on: connection),
                      wave.approval.desiredManifestSHA256 == desiredManifestSHA256 else {
                    throw ClusterDisruptionPermitError.unresolvedPredecessor
                }
                for dispatch in wave.dispatches where current.contains(where: { $0.dispatch == dispatch && $0.completed }) {
                    guard verified.updateValue(dispatch.replacementResourceUUID, forKey: dispatch.permit.target.placementID) == nil else {
                        throw ClusterDisruptionPermitError.stalePermit
                    }
                }
            }
            return verified
        }
    }

    package func authorizeWave(
        approval: ClusterRollingUpdateApproval, confirmation: String, desiredManifest: String, operation: ClusterInitialUpJournal.Entry,
        authority: ClusterWorkerRemovalAuthority, observations: [ClusterDisruptionObservation],
        controlPreparations: [UUID: ClusterControlRolloutPreparation] = [:], now: Date
    ) throws -> AuthorizedWave {
        try approval.requireScope(operation, authority: authority)
        guard try approval.sha256() == confirmation,
              SHA256.hash(data: Data(desiredManifest.utf8)).map({ String(format: "%02x", $0) }).joined() == approval.desiredManifestSHA256 else {
            throw ClusterDisruptionPermitError.invalidScope
        }
        let currentManifest = try ManifestValidator.validated(operation.inputs.canonicalManifest)
        let desired = try ManifestValidator.validated(desiredManifest)
        guard try ManifestCanonicalEncoder.encode(desired) == desiredManifest else { throw ClusterDisruptionPermitError.invalidScope }
        let changed = try Self.imageOnlyChange(from: currentManifest, to: desired)
        let controlTargets = approval.targets.filter { $0.placement.nodeUUID == authority.controlNodeUUID }
        let controlIDs = Set(controlTargets.compactMap { UUID(uuidString: $0.placement.identifier(projectUUID: operation.projectUUID)) })
        return try withScope(operation, authority: authority, now: now) { scope, timestamp, connection in
            try ClusterInitialUpJournal.requireCurrentOperator(approval.subjectID, generation: approval.operatorGeneration, on: connection)
            var current = try rows(in: scope, on: connection)
            if let saved = try loadWave(confirmation, scope: scope, rows: current, timestamp: timestamp, on: connection) {
                guard saved.approval == approval else { throw ClusterDisruptionPermitError.stalePermit }
                return saved
            }
            guard try !ClusterControlRunJournal.hasPendingRun(project: operation.projectUUID, on: connection) else {
                throw ClusterDisruptionPermitError.unresolvedPredecessor
            }
            guard Set(controlPreparations.keys) == controlIDs else { throw ClusterDisruptionPermitError.invalidScope }
            guard try latestAbandonedApproval(operation.operationUUID, on: connection) == approval.replacesExpiredApprovalSHA256 else {
                throw ClusterDisruptionPermitError.stalePermit
            }

            let priorApprovals = try connection.query("""
                SELECT plan_hash FROM operation_ledger
                WHERE planned_action_type = ? AND idempotency_key = ? AND status = 'recorded'
                ORDER BY rowid LIMIT ?
                """, bindings: [.text(AuthorizedWave.action), key(operation.operationUUID), .int(scope.placements.count + 1)])
            guard priorApprovals.count <= scope.placements.count, current.allSatisfy(\.completed) else {
                throw ClusterDisruptionPermitError.unresolvedPredecessor
            }
            for prior in priorApprovals {
                guard let digest = prior.first ?? nil, let wave = try loadWave(digest, scope: scope, rows: current, timestamp: timestamp, on: connection),
                      wave.approval.desiredManifestSHA256 == approval.desiredManifestSHA256 else {
                    throw ClusterDisruptionPermitError.unresolvedPredecessor
                }
            }
            let facts = try measureBudget(observations, scope: scope, authority: authority, timestamp: timestamp, on: connection)
            let leaves = Dictionary(uniqueKeysWithValues: observations.compactMap { observation in
                observation.serverSHA256.map { (observation.fact.target.placementID, $0) }
            })
            let (expiry, overflow) = timestamp.addingReportingOverflow(Int64(min(approval.timeoutSeconds, 120)) * 1_000)
            guard !overflow else { throw ClusterDisruptionPermitError.invalidScope }
            var dispatched: [AuthorizedWave.Target] = []
            for approved in approval.targets {
                guard let placementID = UUID(uuidString: approved.placement.identifier(projectUUID: approval.projectUUID)),
                      let target = scope.placements[placementID]?.target,
                      let permitID = AuthorizedWave.permitID(confirmation, placement: placementID), approved.placement.serviceName == changed,
                      leaves[placementID] == approved.serverSHA256, facts[placementID]?.resourceUUID == approved.previousResourceUUID,
                      !current.contains(where: { $0.permit.target.placementID == placementID ||
                          $0.dispatch?.replacementResourceUUID == approved.replacementResourceUUID }),
                      !facts.values.contains(where: { $0.resourceUUID == approved.replacementResourceUUID }) else {
                    throw ClusterDisruptionPermitError.invalidObservation
                }
                let local = controlPreparations[placementID]
                if let local {
                    guard try ClusterInitialUpJournal.loadReplacement(project: operation.projectUUID, authority: authority,
                        on: connection) == nil else { throw ClusterDisruptionPermitError.invalidScope }
                    try local.requireMatches(approved, manifest: approval.desiredManifestSHA256)
                    try local.requireCurrent(approved, operation: operation, placementID: placementID, on: connection)
                }
                try ClusterNodeRepository.requireRolloutTarget(target.nodeUUID, role: local == nil ? .worker : .control,
                                                               now: timestamp, on: connection)
                let observed = try requireBudget(target, scope: scope, rows: current, facts: facts)
                let permit = try scope.permit(id: permitID, target: target)
                let dispatch = ClusterDisruptionDispatch(permit: permit, authorizedAtMilliseconds: timestamp,
                    previousObservationSequence: observed.sequence, previousResourceUUID: approved.previousResourceUUID,
                    replacementResourceUUID: approved.replacementResourceUUID)
                try connection.run("""
                    INSERT INTO cluster_disruption_permits (
                        permit_uuid, cluster_operation_uuid, placement_id, mode, reserved_at_ms, dispatched_at_ms,
                        previous_observation_sequence, previous_resource_uuid, promoted_resource_uuid
                    ) VALUES (?, ?, ?, 'rollout', ?, ?, ?, ?, ?)
                    """, bindings: [key(permit.id), key(operation.operationUUID), key(placementID), .int64(timestamp), .int64(timestamp),
                        .int64(observed.sequence), key(approved.previousResourceUUID), key(approved.replacementResourceUUID)])
                current.append(Row(permit: permit, reservedAt: timestamp, dispatch: dispatch, completed: false))
                dispatched.append(.init(dispatch: dispatch, observation: observed, controlPreparation: local))
            }
            let wave = AuthorizedWave(approval: approval, targets: dispatched, expiresAtMilliseconds: expiry)
            let payload = try ControlPlaneCanonicalJSON.encode(wave)
            guard payload.count <= AuthorizedWave.maximumBytes else { throw ClusterDisruptionPermitError.invalidScope }
            let stamp = ISO8601DateFormatter().string(from: now)
            try connection.run("""
                INSERT INTO operation_ledger (
                    id, created_at, updated_at, planned_action_type, status, idempotency_key, plan_hash, payload_json_redacted
                ) VALUES (?, ?, ?, ?, 'recorded', ?, ?, ?)
                """, bindings: [
                    .text(AuthorizedWave.id(confirmation)), .text(stamp), .text(stamp), .text(AuthorizedWave.action),
                    key(operation.operationUUID), .text(confirmation), .text(String(decoding: payload, as: UTF8.self))
                ])
            return wave
        }
    }

    func loadWave(
        _ digest: String, scope: Scope, rows: [Row], timestamp: Int64, on connection: SQLiteConnection
    ) throws -> AuthorizedWave? {
        guard let row = try connection.query("""
            SELECT planned_action_type, status, idempotency_key, plan_hash,
                CASE WHEN length(CAST(payload_json_redacted AS BLOB)) BETWEEN 1 AND ? THEN payload_json_redacted END
            FROM operation_ledger WHERE id = ?
            """, bindings: [.int(AuthorizedWave.maximumBytes), .text(AuthorizedWave.id(digest))]).first else { return nil }
        if Array(row.prefix(4)) == [AuthorizedWave.action, "abandoned", scope.operation.operationUUID.uuidString.lowercased(), digest] {
            return nil
        }
        guard let payload = row[4], row == [AuthorizedWave.action, "recorded", scope.operation.operationUUID.uuidString.lowercased(), digest, payload],
              let wave = try? JSONDecoder().decode(AuthorizedWave.self, from: Data(payload.utf8)),
              try ControlPlaneCanonicalJSON.encode(wave) == Data(payload.utf8), try wave.approval.sha256() == digest,
              wave.targets.count == wave.approval.targets.count,
              let activatedAt = wave.targets.first?.dispatch.authorizedAtMilliseconds,
              activatedAt > 0, activatedAt <= timestamp, wave.expiresAtMilliseconds > activatedAt,
              wave.expiresAtMilliseconds - activatedAt == Int64(min(wave.approval.timeoutSeconds, 120)) * 1_000 else {
            throw ClusterDisruptionPermitError.invalidScope
        }
        let permits = Dictionary(uniqueKeysWithValues: rows.map { ($0.permit.id, $0) })
        for (target, prepared) in zip(wave.approval.targets, wave.targets) {
            let dispatch = prepared.dispatch
            let permit = dispatch.permit
            try dispatch.requirePredecessorObservation(prepared.observation)
            if let local = prepared.controlPreparation {
                guard target.placement.nodeUUID == scope.operation.options.controlNodeUUID else {
                    throw ClusterDisruptionPermitError.stalePermit
                }
                try local.requireMatches(target, manifest: wave.approval.desiredManifestSHA256)
            } else if target.placement.nodeUUID == scope.operation.options.controlNodeUUID {
                throw ClusterDisruptionPermitError.stalePermit
            }
            guard permits[permit.id]?.dispatch == dispatch, dispatch.authorizedAtMilliseconds == activatedAt,
                  permit.id == AuthorizedWave.permitID(digest, placement: permit.target.placementID),
                  permit.assignment == target.assignment, dispatch.previousResourceUUID == target.previousResourceUUID,
                  dispatch.replacementResourceUUID == target.replacementResourceUUID,
                  permit.target.placementID.uuidString.lowercased() == target.placement.identifier(projectUUID: scope.operation.projectUUID) else {
                throw ClusterDisruptionPermitError.stalePermit
            }
        }
        return wave
    }

    private static func imageOnlyChange(from current: HostwrightManifest, to desired: HostwrightManifest) throws -> String {
        var expected = current
        let images = Dictionary(uniqueKeysWithValues: desired.services.compactMap { service in service.image.map { (service.name, $0) } })
        var changed: [String] = []
        for index in expected.services.indices {
            if let image = images[expected.services[index].name], image != expected.services[index].image {
                expected.services[index].image = image
                changed.append(expected.services[index].name)
            }
        }
        guard expected == desired, changed.count == 1, let service = changed.first else {
            throw ClusterDisruptionPermitError.invalidScope
        }
        return service
    }
}
