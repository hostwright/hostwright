import Foundation
import HostwrightCore
import HostwrightObservability

package struct ClusterWorkerAssignmentJournal: Sendable {
    package enum Admission: Equatable, Sendable { case accepted, replayed }
    package static let maximumProjectPageSize = 64

    private let store: SQLiteStateStore

    package init(store: SQLiteStateStore) { self.store = store }

    package func accept(
        _ binding: ClusterAssignmentBinding, inputs: ClusterAssignmentRecoveryInputs,
        operationUUID: UUID, authority: ClusterWorkerAssignmentAuthority, intent: OperationGroupRecord? = nil,
        imageTrust: ClusterDelegatedImageTrustBundle? = nil,
        requireLiveSession: () throws -> Void = {}
    ) throws -> Admission {
        try accept(binding, inputs: inputs, operationUUID: operationUUID, authority: authority, intent: intent,
                   predecessor: nil, imageTrust: imageTrust, requireLiveSession: requireLiveSession)
    }

    package func acceptDown(
        _ binding: ClusterAssignmentBinding, replacing previous: ClusterAssignmentBinding, previousOperation: UUID,
        inputs: ClusterAssignmentRecoveryInputs, operationUUID: UUID, authority: ClusterWorkerAssignmentAuthority,
        intent: OperationGroupRecord, kind: ClusterInitialUpJournal.TeardownKind = .down, requireLiveSession: () throws -> Void
    ) throws -> Admission {
        guard previous.projectUUID == binding.projectUUID, previous.generation < Int64.max,
              binding.generation == previous.generation + 1,
              previous.assignmentUUID != binding.assignmentUUID, previous.fencingToken != binding.fencingToken,
              previousOperation != operationUUID else { throw ClusterAssignmentStateError.invalidBinding }
        try inputs.requireMatching(previous)
        return try accept(binding, inputs: inputs, operationUUID: operationUUID, authority: authority, intent: intent,
                          predecessor: (previous, previousOperation), imageTrust: nil, teardownKind: kind, requireLiveSession: requireLiveSession)
    }

    package func acceptRemoval(
        _ binding: ClusterAssignmentBinding, replacing down: ClusterAssignmentBinding, downOperation: UUID,
        inputs: ClusterAssignmentRecoveryInputs, operationUUID: UUID, authority: ClusterWorkerAssignmentAuthority,
        intent: OperationGroupRecord, requireLiveSession: () throws -> Void
    ) throws -> Admission {
        guard down.projectUUID == binding.projectUUID, down.generation < Int64.max,
              binding.generation == down.generation + 1, binding.assignmentUUID != down.assignmentUUID,
              binding.fencingToken != down.fencingToken, operationUUID != downOperation else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        try inputs.requireMatching(down)
        return try accept(binding, inputs: inputs, operationUUID: operationUUID, authority: authority, intent: intent,
                          predecessor: (down, downOperation), imageTrust: nil, completedTeardown: .down,
                          requireLiveSession: requireLiveSession)
    }

    package func acceptStart(
        _ binding: ClusterAssignmentBinding, replacing stopped: ClusterAssignmentBinding, stoppedOperation: UUID,
        inputs: ClusterAssignmentRecoveryInputs, operationUUID: UUID, authority: ClusterWorkerAssignmentAuthority,
        intent: OperationGroupRecord, kind: ClusterInitialUpJournal.TeardownKind,
        imageTrust: ClusterDelegatedImageTrustBundle? = nil, requireLiveSession: () throws -> Void
    ) throws -> Admission {
        guard stopped.projectUUID == binding.projectUUID, stopped.generation < Int64.max,
              binding.generation == stopped.generation + 1, stopped.assignmentUUID != binding.assignmentUUID,
              stopped.fencingToken != binding.fencingToken, stoppedOperation != operationUUID else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        try inputs.requireMatching(stopped)
        return try accept(binding, inputs: inputs, operationUUID: operationUUID, authority: authority, intent: intent,
                          predecessor: (stopped, stoppedOperation), imageTrust: imageTrust, completedTeardown: kind,
                          startsRetainedReplicas: true, requireLiveSession: requireLiveSession)
    }

    package func requireCompletedDown(
        _ binding: ClusterAssignmentBinding, operation: UUID, authority: ClusterWorkerAssignmentAuthority
    ) throws {
        try requireCompletedTeardown(binding, operation: operation, authority: authority, kind: .down)
    }

    package func requireCompletedTeardown(
        _ binding: ClusterAssignmentBinding, operation: UUID, authority: ClusterWorkerAssignmentAuthority,
        kind: ClusterInitialUpJournal.TeardownKind
    ) throws {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try authority.require(on: connection)
                guard let assignment = try load(binding, on: connection), assignment.clusterOperationUUID == operation else {
                    throw ClusterAssignmentStateError.staleAssignment
                }
                try assignment.requireCurrent(on: connection)
                try Self.requireTeardownReceipt(binding, operation: operation, kind: kind, on: connection)
            }
        }
    }

    private static func requireTeardownReceipt(
        _ binding: ClusterAssignmentBinding, operation: UUID, kind: ClusterInitialUpJournal.TeardownKind, on connection: SQLiteConnection
    ) throws {
        guard try Self.stopMarker(for: binding, on: connection) == nil, try connection.query("""
            SELECT 1 FROM operation_groups
            WHERE operation_id = ? AND group_kind = 'lifecycle-v1' AND planned_action_type = ?
                  AND group_idempotency_key = ? AND plan_hash = ? AND fencing_token = ?
                  AND status = 'succeeded' AND checkpoint = 'verified' AND lock_owner IS NULL AND lock_expires_at IS NULL
            LIMIT 2
            """, bindings: [.text(operation.uuidString.lowercased()), .text(kind.rawValue), .text(binding.nodePlanSHA256), .text(binding.nodePlanSHA256),
                           .text(binding.fencingToken.uuidString.lowercased())]) == [["1"]] else {
            throw ClusterAssignmentStateError.staleAssignment
        }
    }

    // Reset fences off ordinary assignment access. This read-only check can only
    // attest a completed stop for the exact successor of the original owner.
    func verifiedRecordedStop(
        project: UUID, cluster: UUID, node: UUID, ownerFence: String, stoppedFence: String,
        resource: String, on connection: SQLiteConnection
    ) throws -> Bool {
        guard let binding = try latestBinding(project: project, cluster: cluster, on: connection),
              binding.fencingToken.uuidString.lowercased() == stoppedFence,
              let current = try load(binding, on: connection), current.nodeUUID == node,
              try connection.query("""
                  SELECT 1 FROM cluster_accepted_assignments prior
                  JOIN cluster_assignment_recovery_inputs inputs USING (assignment_uuid)
                  WHERE prior.cluster_uuid = ? AND prior.project_uuid = ? AND prior.generation = ?
                      AND prior.fencing_token = ? AND prior.placement_map_sha256 = ? AND prior.manifest_sha256 = ?
                      AND inputs.node_uuid = ? AND inputs.control_node_uuid = ? AND inputs.cluster_uuid = prior.cluster_uuid
                  LIMIT 2
                  """, bindings: [.text(cluster.uuidString.lowercased()), .text(project.uuidString.lowercased()),
                      .int64(binding.generation - 1), .text(ownerFence), .text(binding.placementMapSHA256),
                      .text(binding.manifestSHA256), .text(node.uuidString.lowercased()),
                      .text(current.controlNodeUUID.uuidString.lowercased())]) == [["1"]] else { return false }
        let groups = try Self.predecessorIntents(for: current, command: "down", on: connection)
        guard groups.count == 1, let group = groups[0][0] else { return false }
        try Self.requireTeardownReceipt(binding, operation: current.clusterOperationUUID, kind: .down, on: connection)
        return try connection.query("""
            SELECT 1 FROM operation_group_steps WHERE group_id = ? AND direction = 'forward'
                AND planned_action_type = 'stop' AND resource_identifier = ? AND status = 'succeeded' LIMIT 2
            """, bindings: [.text(group), .text(resource)]) == [["1"]]
    }

    package func acceptSupersededStop(
        _ binding: ClusterAssignmentBinding, replacing previous: ClusterAssignmentBinding, previousOperation: UUID,
        inputs: ClusterAssignmentRecoveryInputs, operationUUID: UUID, authority: ClusterWorkerAssignmentAuthority,
        intent: OperationGroupRecord, retiresLocalPlacements: Bool = false, requireLiveSession: () throws -> Void
    ) throws -> Admission {
        guard previous.projectUUID == binding.projectUUID, binding.generation > previous.generation,
              binding.assignmentUUID != previous.assignmentUUID, binding.fencingToken != previous.fencingToken,
              (binding.manifestSHA256 != previous.manifestSHA256) == retiresLocalPlacements,
              binding.placementMapSHA256 != previous.placementMapSHA256,
              operationUUID != previousOperation else { throw ClusterAssignmentStateError.invalidBinding }
        let stop = SupersededStop(predecessor: previous, operation: previousOperation, groupID: intent.id,
                                  retiresLocalPlacements: retiresLocalPlacements ? true : nil)
        return try accept(binding, inputs: inputs, operationUUID: operationUUID, authority: authority, intent: intent,
                          predecessor: (previous, previousOperation), imageTrust: nil, stop: stop, requireLiveSession: requireLiveSession)
    }

    private struct SupersededStop: Codable {
        let predecessor: ClusterAssignmentBinding
        let operation: UUID
        let groupID: String
        let retiresLocalPlacements: Bool?

        func matchesManifest(_ before: ClusterAssignmentRecoveryInputs, _ after: ClusterAssignmentRecoveryInputs) -> Bool {
            (before.canonicalManifest != after.canonicalManifest) == (retiresLocalPlacements == true)
        }

        func encode() throws -> String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return String(decoding: try encoder.encode(self), as: UTF8.self)
        }
    }

    private func accept(
        _ binding: ClusterAssignmentBinding, inputs: ClusterAssignmentRecoveryInputs,
        operationUUID: UUID, authority: ClusterWorkerAssignmentAuthority, intent: OperationGroupRecord?,
        predecessor: (binding: ClusterAssignmentBinding, operation: UUID)?, imageTrust: ClusterDelegatedImageTrustBundle?,
        stop: SupersededStop? = nil, completedTeardown: ClusterInitialUpJournal.TeardownKind? = nil, startsRetainedReplicas: Bool = false,
        teardownKind: ClusterInitialUpJournal.TeardownKind = .down, requireLiveSession: () throws -> Void
    ) throws -> Admission {
        try inputs.requireMatching(binding)
        try imageTrust?.validate()
        let trustedScope = try imageTrust.map { bundle in
            try ClusterWorkerImageTrustScope(assignment: ClusterAcceptedAssignment(
                binding: binding, inputs: inputs, nodeUUID: authority.nodeUUID, controlNodeUUID: authority.controlNodeUUID,
                clusterOperationUUID: operationUUID
            ), expectedPolicySHA256: bundle.policySHA256)
        }
        if let intent {
            let command: String
            if completedTeardown != nil { command = startsRetainedReplicas ? "start" : "rm" }
            else if stop != nil { command = "stop" }
            else { command = predecessor != nil ? teardownKind.rawValue : "up" }
            guard intent.operationID == operationUUID.uuidString.lowercased(), intent.groupKind == "lifecycle-v1",
                  intent.plannedActionType == command, intent.checkpoint == "intent-persisted", intent.status == .interrupted,
                  intent.lockOwner == nil, intent.lockExpiresAt == nil, intent.planHash == binding.nodePlanSHA256,
                  intent.groupIdempotencyKey == binding.nodePlanSHA256, intent.fencingToken == binding.fencingToken.uuidString.lowercased()
            else { throw ClusterAssignmentStateError.invalidBinding }
        }
        let stopJSON = try stop?.encode()
        return try StateUpgradeService(store: store).withSerializedLifecycleMutation(lockWaitMilliseconds: 30_000) {
            try store.withValidatedConnection { connection in
                try Self.commitAdmission(on: connection, requireLiveSession: requireLiveSession) {
                    try authority.require(on: connection)
                    let project = binding.projectUUID
                    let current = try latestBinding(project: project, cluster: authority.clusterUUID, on: connection)
                    if let predecessor {
                        guard current == predecessor.binding || current == binding,
                              let prior = try load(predecessor.binding, on: connection),
                              prior.clusterOperationUUID == predecessor.operation,
                              stop?.matchesManifest(prior.inputs, inputs) ?? (prior.inputs == inputs) else {
                            throw ClusterAssignmentStateError.staleAssignment
                        }
                        try prior.requireStored(latest: current == predecessor.binding, on: connection)
                        if let completedTeardown {
                            try Self.requireTeardownReceipt(predecessor.binding, operation: predecessor.operation, kind: completedTeardown, on: connection)
                        }
                    }
                    if let previous = current {
                        guard previous.generation <= binding.generation else { throw ClusterAssignmentStateError.staleAssignment }
                        if previous.generation == binding.generation {
                            guard previous == binding,
                                  let retained = try load(previous, on: connection), retained.inputs == inputs,
                                  retained.clusterOperationUUID == operationUUID else {
                                throw ClusterAssignmentStateError.conflictingReplay
                            }
                            try retained.requireCurrent(on: connection)
                            guard try Self.stopMarker(for: binding, on: connection) == stopJSON else {
                                throw ClusterAssignmentStateError.conflictingReplay
                            }
                            if predecessor != nil, let intent {
                                let rows = try Self.predecessorIntents(for: retained, command: intent.plannedActionType, on: connection)
                                guard rows == [[intent.id, intent.redacted().intentJSONRedacted]] else {
                                    throw ClusterAssignmentStateError.conflictingReplay
                                }
                            }
                            if let imageTrust, let trustedScope {
                                try ClusterDelegatedImageTrustRepository(store: store).receiveFromControl(
                                    imageTrust.records, scope: trustedScope, now: Date(), on: connection, requireExisting: true
                                )
                            }
                            return .replayed
                        }
                    }
                    try Self.requireUnusedIdentity(
                        assignment: binding.assignmentUUID, project: binding.projectUUID, fence: binding.fencingToken,
                        cluster: authority.clusterUUID, operation: operationUUID, on: connection
                    )
                    try insert(binding, inputs: inputs, operationUUID: operationUUID, authority: authority, stopJSON: stopJSON, on: connection)
                    if let imageTrust, let trustedScope {
                        guard intent != nil else { throw ClusterDelegatedImageTrustError.bindingMismatch }
                        try ClusterDelegatedImageTrustRepository(store: store).receiveFromControl(
                            imageTrust.records, scope: trustedScope, now: Date(), on: connection
                        )
                    }
                    if let intent {
                        try store.operationGroups.insert(intent.redacted(), on: connection)
                    }
                    let event = try EventLedger.clusterRecord(
                        .assignmentAccepted, operation: ClusterOperationContext(clusterOperationUUID: operationUUID),
                        nodeUUID: authority.nodeUUID
                    )
                    try EventLedger.insert(event.redacted(), on: connection)
                    return .accepted
                }
            }
        }
    }

    private static func predecessorIntents(
        for assignment: ClusterAcceptedAssignment, command: String, on connection: SQLiteConnection
    ) throws -> [[String?]] {
        try connection.query(
            """
            SELECT id, intent_json_redacted FROM operation_groups
            WHERE operation_id = ? AND group_kind = 'lifecycle-v1' AND planned_action_type = ?
                AND plan_hash = ? AND group_idempotency_key = ? AND fencing_token = ?
            LIMIT 2
            """,
            bindings: [.text(assignment.clusterOperationUUID.uuidString.lowercased()), .text(command),
                       .text(assignment.binding.nodePlanSHA256), .text(assignment.binding.nodePlanSHA256), .text(assignment.binding.fencingToken.uuidString.lowercased())]
        )
    }

    private struct HandoffRefused: StateTransactionPreservedError {
        let cause: any Error
    }

    private static func commitAdmission(
        on connection: SQLiteConnection, requireLiveSession: () throws -> Void, _ admit: () throws -> Admission
    ) throws -> Admission {
        do {
            return try connection.transaction {
                let admission = try admit()
                do { try requireLiveSession() }
                catch { throw HandoffRefused(cause: error) }
                return admission
            }
        } catch let failure as HandoffRefused {
            throw failure.cause
        }
    }

    package func current(project: UUID) throws -> ClusterAcceptedAssignment? {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                guard let row = try connection.query(
                    """
                    SELECT cluster_uuid FROM cluster_membership WHERE singleton = 1
                    AND NOT EXISTS (SELECT 1 FROM cluster_worker_reset WHERE completed = 0)
                    """
                ).first, let cluster = row[0].flatMap(UUID.init(uuidString:)),
                let binding = try latestBinding(project: project, cluster: cluster, on: connection) else { return nil }
                guard let assignment = try load(binding, on: connection) else { throw ClusterAssignmentStateError.invalidBinding }
                try assignment.requireCurrent(on: connection)
                return assignment
            }
        }
    }

    package func acceptedGeneration(
        project: UUID, authority: ClusterWorkerAssignmentAuthority
    ) throws -> ClusterWorkerAcceptedGeneration? {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try authority.require(on: connection)
                guard let binding = try latestBinding(project: project, cluster: authority.clusterUUID, on: connection) else { return nil }
                guard let accepted = try load(binding, on: connection), accepted.nodeUUID == authority.nodeUUID,
                      accepted.controlNodeUUID == authority.controlNodeUUID else {
                    throw ClusterAssignmentStateError.invalidBinding
                }
                try accepted.requireCurrent(on: connection)
                let retained = try connection.query(
                    """
                    SELECT id FROM operation_groups
                    WHERE group_kind = 'lifecycle-v1' AND plan_hash = ? AND group_idempotency_key = ?
                        AND fencing_token = ? AND operation_id = ?
                    ORDER BY updated_at DESC, created_at DESC, rowid DESC LIMIT 1
                    """,
                    bindings: [.text(binding.nodePlanSHA256), .text(binding.nodePlanSHA256),
                        .text(binding.fencingToken.uuidString.lowercased()), .text(accepted.clusterOperationUUID.uuidString.lowercased())]
                ).first?.first ?? nil
                let recoveryGroup = retained.flatMap(UUID.init(uuidString:))
                guard retained == nil || recoveryGroup != nil else { throw ClusterAssignmentStateError.invalidBinding }
                return try ClusterWorkerAcceptedGeneration(
                    projectUUID: project, assignmentUUID: binding.assignmentUUID, generation: binding.generation,
                    fencingToken: binding.fencingToken, operationUUID: accepted.clusterOperationUUID,
                    nodePlanSHA256: binding.nodePlanSHA256, recoveryGroupUUID: recoveryGroup
                )
            }
        }
    }

    package func currentProjects(after project: UUID? = nil) throws -> [UUID] {
        try store.withValidatedConnection(readOnly: true) { connection in
            let rows = try connection.query(
                """
                SELECT accepted.project_uuid
                FROM cluster_accepted_assignments AS accepted
                JOIN cluster_assignment_recovery_inputs AS inputs USING (assignment_uuid, cluster_uuid)
                JOIN cluster_membership AS membership
                    ON inputs.cluster_uuid = membership.cluster_uuid AND inputs.node_uuid = membership.node_uuid
                    AND inputs.control_node_uuid = membership.control_node_uuid
                    AND inputs.authority_sha256 = membership.ca_certificate_sha256
                WHERE membership.singleton = 1 AND inputs.accepted_release = ? AND accepted.project_uuid > ?
                    AND NOT EXISTS (SELECT 1 FROM cluster_worker_reset WHERE completed = 0)
                    AND NOT EXISTS (
                        SELECT 1 FROM cluster_accepted_assignments AS newer
                        WHERE newer.cluster_uuid = accepted.cluster_uuid AND newer.project_uuid = accepted.project_uuid
                            AND newer.generation > accepted.generation
                    )
                ORDER BY accepted.project_uuid LIMIT ?
                """,
                bindings: [
                    .text(HostwrightIdentity.version), .text(project?.uuidString.lowercased() ?? ""),
                    .int(Self.maximumProjectPageSize)
                ]
            )
            return try rows.map { row in
                guard let project = row[0].flatMap(UUID.init(uuidString:)) else {
                    throw ClusterAssignmentStateError.invalidBinding
                }
                return project
            }
        }
    }

    package func withPersistedCurrent<Result>(
        _ expected: ClusterAcceptedAssignment, _ reconcile: (ClusterAcceptedAssignment) async throws -> Result
    ) async throws -> Result {
        try await StateUpgradeService(store: store).withSerializedLifecycleMutation(lockWaitMilliseconds: 30_000) {
            guard let current = try current(project: expected.binding.projectUUID), current == expected else {
                throw ClusterAssignmentStateError.staleAssignment
            }
            return try await reconcile(current)
        }
    }

    package func preview<Result>(
        _ offer: ClusterAssignmentOffer, operationUUID: UUID, authority: ClusterWorkerAssignmentAuthority,
        _ plan: (ClusterAssignmentPlanningInput) throws -> Result
    ) throws -> Result {
        func requireFreshOffer() throws {
            try store.withValidatedConnection(readOnly: true) { connection in
                try connection.transaction {
                    try authority.require(on: connection)
                    if let current = try latestBinding(project: offer.projectUUID, cluster: authority.clusterUUID, on: connection),
                       current.generation >= offer.generation {
                        throw ClusterAssignmentStateError.staleAssignment
                    }
                    try Self.requireUnusedIdentity(
                        assignment: offer.assignmentUUID, project: offer.projectUUID, fence: offer.fencingToken,
                        cluster: authority.clusterUUID, operation: operationUUID, on: connection
                    )
                }
            }
        }
        try requireFreshOffer()
        let result = try plan(ClusterAssignmentPlanningInput(offer: offer, operationUUID: operationUUID, authority: authority))
        try requireFreshOffer()
        return result
    }

    package func requireCurrent(
        _ assignment: ClusterAcceptedAssignment, authority: ClusterWorkerAssignmentAuthority
    ) throws {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try authority.require(on: connection)
                try assignment.requireCurrent(on: connection)
            }
        }
    }

    package func recordServiceStreamDenial(
        binding: ClusterAssignmentBinding, operation: UUID?, authority: ClusterWorkerAssignmentAuthority,
        requireLiveSession: () throws -> Void
    ) throws {
        try store.withValidatedConnection { connection in
            try connection.transaction {
                try authority.require(on: connection)
                let current = try latestBinding(project: binding.projectUUID, cluster: authority.clusterUUID, on: connection)
                let context: ClusterOperationContext
                if let operation, current == binding, let assignment = try load(binding, on: connection),
                   assignment.clusterOperationUUID == operation {
                    try assignment.requireCurrent(on: connection)
                    context = .init(clusterOperationUUID: assignment.clusterOperationUUID)
                } else {
                    context = .init()
                }
                try requireLiveSession()
                try EventLedger.insertServiceStreamDenial(operation: context, node: authority.nodeUUID, on: connection)
                try requireLiveSession()
            }
        }
    }

    package func predecessorForDown(
        _ previous: ClusterAssignmentBinding, operationUUID: UUID, successor: ClusterAcceptedAssignment,
        authority: ClusterWorkerAssignmentAuthority, kind: ClusterInitialUpJournal.TeardownKind = .down
    ) throws -> ClusterAcceptedAssignment {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try authority.require(on: connection)
                return try downPredecessor(previous, operationUUID: operationUUID, successor: successor, kind: kind, on: connection)
            }
        }
    }

    package func endedAssignmentLineage(
        _ previous: ClusterAssignmentBinding, operationUUID: UUID, successor: ClusterAcceptedAssignment,
        authority: ClusterWorkerAssignmentAuthority, kind: ClusterInitialUpJournal.TeardownKind
    ) throws -> [ClusterAcceptedAssignment] {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try authority.require(on: connection)
                let predecessor = try downPredecessor(previous, operationUUID: operationUUID, successor: successor, kind: kind, on: connection)
                try Self.requireTeardownReceipt(successor.binding, operation: successor.clusterOperationUUID, kind: kind, on: connection)
                return try verifiedStopLineage(from: predecessor, on: connection)
            }
        }
    }

    private func downPredecessor(
        _ previous: ClusterAssignmentBinding, operationUUID: UUID, successor: ClusterAcceptedAssignment,
        kind: ClusterInitialUpJournal.TeardownKind, on connection: SQLiteConnection
    ) throws -> ClusterAcceptedAssignment {
        guard previous.projectUUID == successor.binding.projectUUID, previous.generation < Int64.max,
              successor.binding.generation == previous.generation + 1 else { throw ClusterAssignmentStateError.invalidBinding }
        try successor.requireCurrent(on: connection)
        guard let prior = try load(previous, on: connection), prior.clusterOperationUUID == operationUUID,
              prior.inputs == successor.inputs else { throw ClusterAssignmentStateError.staleAssignment }
        try prior.requireStored(latest: false, on: connection)
        guard try Self.predecessorIntents(for: successor, command: kind.rawValue, on: connection).count == 1,
              try Self.stopMarker(for: successor.binding, on: connection) == nil else { throw ClusterAssignmentStateError.staleAssignment }
        return prior
    }

    package func predecessorForSupersededStop(
        successor: ClusterAcceptedAssignment, authority: ClusterWorkerAssignmentAuthority
    ) throws -> ClusterAcceptedAssignment {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try authority.require(on: connection)
                try successor.requireCurrent(on: connection)
                guard let encoded = try Self.stopMarker(for: successor.binding, on: connection),
                      let stop = try? JSONDecoder().decode(SupersededStop.self, from: Data(encoded.utf8)) else {
                    throw ClusterAssignmentStateError.staleAssignment
                }
                return try stopPredecessor(stop, successor: successor, on: connection)
            }
        }
    }

    package func verifiedStopOwnershipSource(
        _ current: ClusterAcceptedAssignment, authority: ClusterWorkerAssignmentAuthority,
        startingAtPredecessor: Bool = false
    ) throws -> ClusterAcceptedAssignment {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try authority.require(on: connection)
                try current.requireCurrent(on: connection)
                var source = current
                if startingAtPredecessor {
                    guard let encoded = try Self.stopMarker(for: current.binding, on: connection),
                          let stop = try? JSONDecoder().decode(SupersededStop.self, from: Data(encoded.utf8)) else {
                        throw ClusterAssignmentStateError.staleAssignment
                    }
                    source = try stopPredecessor(stop, successor: current, on: connection)
                }
                return try verifiedStopLineage(from: source, on: connection).last ?? source
            }
        }
    }

    package func restartLineage(
        for current: ClusterAcceptedAssignment, credential: ClusterWorkerMembershipRepository.Credential
    ) throws -> [ClusterAcceptedAssignment] {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try restartLineage(for: current, credential: credential, on: connection)
            }
        }
    }

    func restartLineage(
        for current: ClusterAcceptedAssignment, credential: ClusterWorkerMembershipRepository.Credential,
        on connection: SQLiteConnection
    ) throws -> [ClusterAcceptedAssignment] {
        guard current.nodeUUID == credential.nodeUUID,
              current.controlNodeUUID == credential.controlNodeUUID,
              Double(credential.expiresAtMilliseconds) > Date().timeIntervalSince1970 * 1_000,
              try ClusterWorkerMembershipRepository(store: store).workerCredential(on: connection) == credential else {
            throw ClusterAssignmentStateError.invalidAuthority
        }
        try current.requireCurrent(on: connection)
        return try verifiedStopLineage(from: current, on: connection)
    }

    private func verifiedStopLineage(
        from current: ClusterAcceptedAssignment, on connection: SQLiteConnection
    ) throws -> [ClusterAcceptedAssignment] {
        var lineage = [current]
        var source = current
        while let encoded = try Self.stopMarker(for: source.binding, on: connection) {
            guard let stop = try? JSONDecoder().decode(SupersededStop.self, from: Data(encoded.utf8)),
                  try connection.query("""
                      SELECT 1 FROM operation_groups
                      WHERE id = ? AND status = 'succeeded' AND checkpoint = 'verified'
                          AND lock_owner IS NULL AND lock_expires_at IS NULL
                      """, bindings: [.text(stop.groupID)]) == [["1"]] else {
                throw ClusterAssignmentStateError.staleAssignment
            }
            source = try stopPredecessor(stop, successor: source, on: connection)
            lineage.append(source)
        }
        return lineage
    }

    private func stopPredecessor(_ stop: SupersededStop, successor: ClusterAcceptedAssignment, on connection: SQLiteConnection) throws -> ClusterAcceptedAssignment {
        guard let prior = try load(stop.predecessor, on: connection), prior.clusterOperationUUID == stop.operation,
              prior.binding.projectUUID == successor.binding.projectUUID,
              prior.binding.generation < successor.binding.generation,
              prior.binding.fencingToken != successor.binding.fencingToken,
              stop.matchesManifest(prior.inputs, successor.inputs) else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        let intents = try Self.predecessorIntents(for: successor, command: "stop", on: connection)
        guard intents.count == 1, intents[0][0] == stop.groupID else { throw ClusterAssignmentStateError.staleAssignment }
        try prior.requireStored(latest: false, on: connection)
        return prior
    }

    private static func stopMarker(for binding: ClusterAssignmentBinding, on connection: SQLiteConnection) throws -> String? {
        try connection.query(
            "SELECT superseded_stop_plan_json FROM cluster_assignment_recovery_inputs WHERE assignment_uuid = ?",
            bindings: [.text(binding.assignmentUUID.uuidString.lowercased())]
        ).first?.first ?? nil
    }

    package func completeScaleDownOwnershipRetirement(
        _ owner: OwnershipRecord, assignment: ClusterAcceptedAssignment, group: String, requireLiveSession: () throws -> Void
    ) throws {
        guard let placement = owner.clusterPlacement, placement.nodeUUID == assignment.nodeUUID,
              owner.projectResourceUUID == assignment.binding.projectUUID.uuidString.lowercased() else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        try store.withValidatedConnection { connection in
            try connection.transaction {
                try assignment.requireCurrent(on: connection)
                guard let encoded = try Self.stopMarker(for: assignment.binding, on: connection),
                      let stop = try? JSONDecoder().decode(SupersededStop.self, from: Data(encoded.utf8)),
                      stop.retiresLocalPlacements == true, stop.groupID == group,
                      try ClusterOwnershipPlacement.containers(projectUUID: assignment.binding.projectUUID, nodeUUID: assignment.nodeUUID, on: connection)
                          .contains(owner) else { throw ClusterAssignmentStateError.staleAssignment }
                try requireLiveSession()
                try connection.run("""
                    DELETE FROM ownership_records
                    WHERE id = ? AND resource_uuid = ? AND fencing_token = ? AND node_uuid = ? AND placement_id = ? AND placement_epoch = ?
                    """, bindings: [.text(owner.id), .text(owner.resourceUUID), .text(owner.fencingToken),
                                     .text(placement.nodeUUID.uuidString.lowercased()), .text(placement.placementID.uuidString.lowercased()),
                                     .int64(placement.epoch)])
                guard try connection.query("SELECT changes()") == [["1"]] else { throw ClusterAssignmentStateError.staleAssignment }
                try requireLiveSession()
            }
        }
    }

    package func withCurrent<Result>(
        _ expected: ClusterAssignmentBinding, operationUUID: UUID, authority: ClusterWorkerAssignmentAuthority,
        _ execute: (ClusterAcceptedAssignment) async throws -> Result
    ) async throws -> Result {
        try await StateUpgradeService(store: store).withSerializedLifecycleMutation(lockWaitMilliseconds: 30_000) {
            let assignment = try store.withValidatedConnection(readOnly: true) { connection in
                try connection.transaction {
                    try authority.require(on: connection)
                    guard let assignment = try load(expected, on: connection),
                          assignment.clusterOperationUUID == operationUUID else {
                        throw ClusterAssignmentStateError.staleAssignment
                    }
                    try assignment.requireCurrent(on: connection)
                    return assignment
                }
            }
            return try await execute(assignment)
        }
    }

    private static func requireUnusedIdentity(
        assignment: UUID, project: UUID, fence: UUID, cluster: UUID, operation: UUID, on connection: SQLiteConnection
    ) throws {
        guard try connection.query(
            """
            SELECT 1 FROM cluster_accepted_assignments
            WHERE assignment_uuid = ? OR (project_uuid = ? AND fencing_token = ?)
            UNION ALL
            SELECT 1 FROM cluster_accepted_assignments AS accepted
            JOIN cluster_assignment_recovery_inputs AS recovery USING (assignment_uuid)
            WHERE accepted.cluster_uuid = ? AND recovery.cluster_operation_uuid = ?
            LIMIT 1
            """,
            bindings: [.text(assignment.uuidString.lowercased()), .text(project.uuidString.lowercased()),
                       .text(fence.uuidString.lowercased()), .text(cluster.uuidString.lowercased()),
                       .text(operation.uuidString.lowercased())]
        ).isEmpty else { throw ClusterAssignmentStateError.conflictingReplay }
    }

    private func insert(
        _ binding: ClusterAssignmentBinding, inputs: ClusterAssignmentRecoveryInputs, operationUUID: UUID,
        authority: ClusterWorkerAssignmentAuthority, stopJSON: String?, on connection: SQLiteConnection
    ) throws {
        let assignment = binding.assignmentUUID.uuidString.lowercased()
        let cluster = authority.clusterUUID.uuidString.lowercased()
        try connection.run(
            """
            INSERT INTO cluster_accepted_assignments (
                assignment_uuid, project_uuid, cluster_uuid, generation, fencing_token,
                manifest_sha256, placement_map_sha256, node_plan_sha256
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            """,
            bindings: [
                .text(assignment), .text(binding.projectUUID.uuidString.lowercased()), .text(cluster), .int64(binding.generation),
                .text(binding.fencingToken.uuidString.lowercased()), .text(binding.manifestSHA256),
                .text(binding.placementMapSHA256), .text(binding.nodePlanSHA256)
            ]
        )
        try connection.run(
            """
            INSERT INTO cluster_assignment_recovery_inputs (
                assignment_uuid, cluster_uuid, node_uuid, control_node_uuid, authority_sha256, accepted_release,
                cluster_operation_uuid, canonical_manifest, placement_map_json, superseded_stop_plan_json
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            bindings: [
                .text(assignment), .text(cluster), .text(authority.nodeUUID.uuidString.lowercased()),
                .text(authority.controlNodeUUID.uuidString.lowercased()), .text(authority.caSHA256), .text(HostwrightIdentity.version),
                .text(operationUUID.uuidString.lowercased()), .text(inputs.canonicalManifest), .text(inputs.canonicalPlacementMapJSON),
                stopJSON.map(SQLiteValue.text) ?? .null
            ]
        )
    }

    private func latestBinding(project: UUID, cluster: UUID, on connection: SQLiteConnection) throws -> ClusterAssignmentBinding? {
        guard let row = try connection.query(
            """
            SELECT assignment_uuid, generation, fencing_token, manifest_sha256, placement_map_sha256, node_plan_sha256
            FROM cluster_accepted_assignments WHERE cluster_uuid = ? AND project_uuid = ?
            ORDER BY generation DESC LIMIT 1
            """,
            bindings: [.text(cluster.uuidString.lowercased()), .text(project.uuidString.lowercased())]
        ).first else { return nil }
        guard let id = row[0].flatMap(UUID.init(uuidString:)), let generation = row[1].flatMap(Int64.init),
              let token = row[2].flatMap(UUID.init(uuidString:)), let manifest = row[3], let map = row[4], let plan = row[5] else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        return try ClusterAssignmentBinding(
            assignmentUUID: id, projectUUID: project, generation: generation, fencingToken: token,
            manifestSHA256: manifest, placementMapSHA256: map, nodePlanSHA256: plan
        )
    }

    private func load(_ binding: ClusterAssignmentBinding, on connection: SQLiteConnection) throws -> ClusterAcceptedAssignment? {
        guard let row = try connection.query(
            """
            SELECT node_uuid, control_node_uuid, cluster_operation_uuid, canonical_manifest, placement_map_json
            FROM cluster_assignment_recovery_inputs WHERE assignment_uuid = ?
            """,
            bindings: [.text(binding.assignmentUUID.uuidString.lowercased())]
        ).first else { return nil }
        guard let node = row[0].flatMap(UUID.init(uuidString:)), let control = row[1].flatMap(UUID.init(uuidString:)),
              let operation = row[2].flatMap(UUID.init(uuidString:)), let manifest = row[3], let map = row[4] else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        let inputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: manifest, canonicalPlacementMapJSON: map)
        try inputs.requireMatching(binding)
        return ClusterAcceptedAssignment(
            binding: binding, inputs: inputs, nodeUUID: node, controlNodeUUID: control, clusterOperationUUID: operation
        )
    }
}
