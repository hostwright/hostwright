import CryptoKit
import Foundation
import HostwrightControlPlane
import HostwrightCore
import HostwrightObservability
import HostwrightRuntime

package enum ClusterWorkerResetError: Error, Equatable, Sendable, StateTransactionPreservedError {
    case workerRequired, confirmationMismatch, removalAuthorityMismatch, cleanupIncomplete
}

package struct ClusterWorkerResetRepository: Sendable {
    package struct Membership: Codable, Equatable, Sendable {
        package let clusterUUID: UUID
        package let nodeUUID: UUID
        package let controlNodeUUID: UUID
        package let epoch: Int64
        package let generation: Int64
        package let authoritySHA256: String
        package let owner: UUID
        package let serverSHA256: String
        package let clientSHA256: String
    }

    package struct Target: Encodable, Equatable, Sendable {
        package struct Run: Encodable, Equatable, Sendable {
            package let context: RuntimeMutationContext
            package let nativeInstanceUUID: UUID?
            package let createClaimed: Bool
        }

        package let projectName: String
        package let serviceName: String
        package let instanceName: String?
        package let resourceIdentifier: String
        package let ownership: RuntimeInventoryOwnershipEvidence
        package let placementID: String
        package let placementEpoch: Int64
        package var run: Run? = nil

        package var identity: RuntimeServiceIdentity {
            RuntimeServiceIdentity(projectName: projectName, serviceName: serviceName, instanceName: instanceName)
        }

        package func matchingRunContainer(in inventory: RuntimeInventory) throws -> RuntimeInventoryContainer? {
            guard let run, inventory.authority == .appleContainerizationRuntimeList else {
                throw ClusterWorkerResetError.cleanupIncomplete
            }
            let matches = inventory.containers.filter {
                $0.name == resourceIdentifier || $0.runtimeID == resourceIdentifier || $0.ownership?.resourceUUID == ownership.resourceUUID
            }
            guard let container = matches.first else { return nil }
            guard matches.count == 1, run.createClaimed, container.name == resourceIdentifier, container.ownership == ownership,
                  let instance = UUID(uuidString: container.runtimeID), instance != UUID(uuidString: ownership.resourceUUID),
                  run.nativeInstanceUUID.map({ $0 == instance }) ?? true else {
                throw ClusterWorkerResetError.cleanupIncomplete
            }
            return container
        }
    }

    package struct Plan: Encodable, Equatable, Sendable {
        package let membership: Membership
        package let targets: [Target]
        package let runSecrets: [ClusterRunSecretBinding]?

        package func sha256() throws -> String {
            try ClusterWorkerResetRepository.digest(self)
        }
    }

    package struct Reset: Equatable, Sendable {
        package let id: UUID
        package let clusterUUID: UUID
        package let nodeUUID: UUID
        package let planSHA256: String
        package let removalProofSHA256: String?
        package let completed: Bool
    }

    package struct CredentialOwner: Equatable, Sendable {
        package let id: UUID
        package let generation: Int64
    }

    private let store: SQLiteStateStore

    package init(store: SQLiteStateStore) { self.store = store }

    package func preview() throws -> Plan {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction { try plan(on: connection) }
        }
    }

    package func status() throws -> Reset? {
        try store.withValidatedConnection(readOnly: true, Self.status)
    }

    package func stageOffline(confirmation: String) throws -> Reset {
        try stage(confirmation: confirmation, removal: nil, requireRunProofAck: false)
    }

    package func stageRemoval(_ intent: ClusterWorkerRemovalIntent, requireRunProofAck: Bool = false) throws -> Reset {
        try intent.validate()
        return try stage(confirmation: nil, removal: intent, requireRunProofAck: requireRunProofAck)
    }

    private func stage(confirmation: String?, removal: ClusterWorkerRemovalIntent?, requireRunProofAck: Bool) throws -> Reset {
        let proof = try removal.map(Self.digest)
        func requireReplay(_ saved: Reset) throws {
            let matches = removal.map { saved.id == $0.id && saved.removalProofSHA256 == proof }
                ?? (confirmation == saved.planSHA256)
            guard matches else { throw ClusterWorkerResetError.confirmationMismatch }
        }
        return try store.withValidatedConnection { connection in
            try connection.transaction {
                let saved = try Self.status(connection)
                if let saved, saved.completed, try Self.membership(connection) == nil {
                    try requireReplay(saved)
                    return saved
                }

                let current = try plan(on: connection)
                let sha = try current.sha256()
                if let confirmation, confirmation != sha { throw ClusterWorkerResetError.confirmationMismatch }
                let member = current.membership
                if let removal {
                    guard removal.clusterUUID == member.clusterUUID, removal.controlNodeUUID == member.controlNodeUUID,
                          removal.workerUUID == member.nodeUUID, removal.authorityGeneration == member.generation,
                          removal.authoritySHA256 == member.authoritySHA256, removal.previousEpoch >= member.epoch,
                          let leaves = removal.activeLeaves else {
                        throw ClusterWorkerResetError.removalAuthorityMismatch
                    }
                    let matchesActive = leaves.serverSHA256 == member.serverSHA256 && leaves.clientSHA256 == member.clientSHA256
                    guard try matchesActive || ClusterWorkerCertificateRotationRepository.matchesPendingRemoval(
                        removal, previousOwner: member.owner, on: connection
                    ) else { throw ClusterWorkerResetError.removalAuthorityMismatch }
                }
                if let saved, !saved.completed {
                    guard saved.clusterUUID == member.clusterUUID, saved.nodeUUID == member.nodeUUID, saved.planSHA256 == sha else {
                        throw ClusterWorkerResetError.confirmationMismatch
                    }
                    try requireReplay(saved)
                    if requireRunProofAck { try Self.requireRunProofDelivery(saved, on: connection) }
                    return saved
                }
                guard try connection.query("""
                    SELECT 1 FROM cluster_worker_credential_owners
                    WHERE owner_uuid = ? AND cluster_uuid = ? AND node_uuid = ? AND authority_generation = ?
                    """, bindings: [Self.key(member.owner), Self.key(member.clusterUUID), Self.key(member.nodeUUID), .int64(member.generation)]) == [["1"]]
                else { throw ClusterWorkerResetError.cleanupIncomplete }
                let reset = Reset(
                    id: removal?.id ?? UUID(), clusterUUID: member.clusterUUID, nodeUUID: member.nodeUUID,
                    planSHA256: sha, removalProofSHA256: proof, completed: false
                )
                try connection.run("DELETE FROM cluster_worker_reset WHERE singleton = 1 AND completed = 1")
                try connection.run("""
                    INSERT INTO cluster_worker_reset (singleton, reset_uuid, cluster_uuid, node_uuid, plan_sha256, removal_proof_sha256)
                    VALUES (1, ?, ?, ?, ?, ?)
                    """, bindings: [
                        Self.key(reset.id), Self.key(reset.clusterUUID), Self.key(reset.nodeUUID),
                        .text(sha), optionalText(proof)
                    ])
                if requireRunProofAck { try Self.requireRunProofDelivery(reset, on: connection) }
                return reset
            }
        }
    }

    package func pendingPlan(for reset: Reset) throws -> Plan {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction { try pendingPlan(for: reset, on: connection) }
        }
    }

    package func confirmsRecordedStop(_ target: Target, reset: Reset, stoppedFence: String) throws -> Bool {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                let plan = try pendingPlan(for: reset, on: connection)
                guard target.run == nil, plan.targets.contains(target),
                      let project = UUID(uuidString: target.ownership.projectUUID) else { return false }
                return try ClusterWorkerAssignmentJournal(store: store).verifiedRecordedStop(
                    project: project, cluster: reset.clusterUUID, node: reset.nodeUUID,
                    ownerFence: target.ownership.fencingToken, stoppedFence: stoppedFence,
                    resource: target.resourceIdentifier, on: connection)
            }
        }
    }

    package func recordRunExit(_ target: Target, reset: Reset, inventory: RuntimeInventory, now: Date = Date()) throws {
        try store.withValidatedConnection { connection in
            try connection.transaction {
                let plan = try pendingPlan(for: reset, on: connection)
                try ClusterWorkerRunJournal(store: store).recordResetRunExit(
                    target, member: plan.membership, inventory: inventory, on: connection, now: now
                )
            }
        }
    }

    package func prepareSecretRemoval(for reset: Reset) throws -> ClusterSecretBindingScope? {
        try store.withValidatedConnection { connection in
            try connection.transaction {
                let current = try pendingPlan(for: reset, on: connection)
                guard let scope = try Self.nextSecretBinding(current.membership, on: connection) else { return nil }
                try connection.run(
                    "UPDATE cluster_secret_bindings SET phase = 'revoking' WHERE binding_uuid = ? AND phase != 'revoked'",
                    bindings: [Self.key(scope.bindingUUID)]
                )
                return scope
            }
        }
    }

    package func prepareRunSecretRemoval(for reset: Reset) throws -> ClusterRunSecretBinding? {
        try store.withValidatedConnection { connection in
            try connection.transaction {
                let current = try pendingPlan(for: reset, on: connection)
                guard let record = try connection.query("""
                    SELECT secret.operation_uuid, secret.workload_uuid, secret.name
                    FROM cluster_ephemeral_run_secrets secret JOIN cluster_ephemeral_runs run USING (operation_uuid)
                    WHERE run.node_uuid = ? AND secret.phase != 'revoked'
                    ORDER BY secret.operation_uuid, secret.name LIMIT 1
                    """, bindings: [Self.key(reset.nodeUUID)]).first else { return nil }
                guard let operation = record[0].flatMap(UUID.init(uuidString:)), let workload = record[1].flatMap(UUID.init(uuidString:)),
                      let name = record[2] else { throw ClusterWorkerResetError.cleanupIncomplete }
                let binding = try ClusterRunSecretBinding(operationUUID: operation, workloadUUID: workload, name: name)
                guard current.runSecrets?.contains(binding) == true else { throw ClusterWorkerResetError.cleanupIncomplete }
                try binding.transition(from: ["reserved", "installed"], to: "revoking", on: connection)
                return binding
            }
        }
    }

    package func recordRunSecretRemoval(_ binding: ClusterRunSecretBinding, reset: Reset) throws {
        try store.withValidatedConnection { connection in
            try connection.transaction {
                let current = try pendingPlan(for: reset, on: connection)
                guard current.runSecrets?.contains(binding) == true else { throw ClusterWorkerResetError.cleanupIncomplete }
                try binding.transition(from: ["revoking"], to: "revoked", on: connection)
            }
        }
    }

    package func recordSecretRemoval(_ scope: ClusterSecretBindingScope, reset: Reset) throws {
        try store.withValidatedConnection { connection in
            try connection.transaction {
                let current = try pendingPlan(for: reset, on: connection)
                guard try Self.nextSecretBinding(current.membership, on: connection) == scope,
                      try connection.query("SELECT phase FROM cluster_secret_bindings WHERE binding_uuid = ?",
                                           bindings: [Self.key(scope.bindingUUID)]) == [["revoking"]] else {
                    throw ClusterWorkerResetError.cleanupIncomplete
                }
                try connection.run(
                    "UPDATE cluster_secret_bindings SET phase = 'revoked' WHERE binding_uuid = ? AND phase = 'revoking'",
                    bindings: [Self.key(scope.bindingUUID)]
                )
                let event = try EventLedger.clusterRecord(
                    .secretRevoked, operation: ClusterOperationContext(clusterOperationUUID: reset.id),
                    nodeUUID: reset.nodeUUID, name: scope.name
                )
                try EventLedger.insert(event.redacted(), on: connection)
            }
        }
    }

    package func credentialOwners(for reset: Reset) throws -> [CredentialOwner] {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                let current = try pendingPlan(for: reset, on: connection)
                guard try !Self.awaitingRunProofAck(reset, on: connection) else { throw ClusterWorkerResetError.cleanupIncomplete }
                try Self.requireSecretsRevoked(current.membership, on: connection)
                return try connection.query("""
                    SELECT owner_uuid, authority_generation FROM cluster_worker_credential_owners
                    WHERE cluster_uuid = ? AND node_uuid = ? ORDER BY owner_uuid LIMIT 64
                    """, bindings: [Self.key(reset.clusterUUID), Self.key(reset.nodeUUID)]).map { row in
                    guard let id = row[0].flatMap(UUID.init(uuidString:)), let generation = row[1].flatMap(Int64.init), generation > 0 else {
                        throw ClusterWorkerResetError.cleanupIncomplete
                    }
                    return CredentialOwner(id: id, generation: generation)
                }
            }
        }
    }

    package func recordCredentialRemoval(_ owner: CredentialOwner, reset: Reset) throws {
        try store.withValidatedConnection { connection in
            try connection.transaction {
                let current = try pendingPlan(for: reset, on: connection)
                guard try !Self.awaitingRunProofAck(reset, on: connection) else { throw ClusterWorkerResetError.cleanupIncomplete }
                try Self.requireSecretsRevoked(current.membership, on: connection)
                try connection.run("""
                    DELETE FROM cluster_worker_credential_owners
                    WHERE owner_uuid = ? AND cluster_uuid = ? AND node_uuid = ? AND authority_generation = ?
                    """, bindings: [Self.key(owner.id), Self.key(reset.clusterUUID), Self.key(reset.nodeUUID), .int64(owner.generation)])
            }
        }
    }

    package func finish(_ reset: Reset, runInventory: RuntimeInventory? = nil, now: Date = Date()) throws {
        try store.withValidatedConnection { connection in
            try connection.transaction {
                let current = try pendingPlan(for: reset, on: connection)
                guard try !Self.awaitingRunProofAck(reset, on: connection) else { throw ClusterWorkerResetError.cleanupIncomplete }
                try Self.requireSecretsRevoked(current.membership, on: connection)
                let scope = [Self.key(reset.clusterUUID), Self.key(reset.nodeUUID)]
                guard try connection.query("""
                    SELECT 1 FROM cluster_worker_credential_owners WHERE cluster_uuid = ? AND node_uuid = ? LIMIT 1
                    """, bindings: scope).isEmpty else { throw ClusterWorkerResetError.cleanupIncomplete }
                let retired = try ClusterWorkerRunJournal(store: store).finishResetRuns(
                    current.membership, inventory: runInventory, on: connection, now: now
                )
                if let digest = reset.removalProofSHA256, !retired.isEmpty, try Self.readRunRemovalProof(reset, on: connection) == nil {
                    let proof = ClusterRunRemovalProof(removalUUID: reset.id, workerUUID: reset.nodeUUID, removalSHA256: digest, runs: retired)
                    try Self.saveRunRemovalProof(proof, on: connection, now: now)
                }
                try connection.run("""
                    DELETE FROM cluster_worker_certificate_rotation WHERE singleton = 1 AND EXISTS (
                        SELECT 1 FROM cluster_membership WHERE singleton = 1 AND cluster_uuid = ? AND node_uuid = ?
                    )
                    """, bindings: scope)
                try connection.run("DELETE FROM cluster_membership WHERE singleton = 1 AND cluster_uuid = ? AND node_uuid = ?", bindings: scope)
                try connection.run("UPDATE cluster_worker_reset SET completed = 1 WHERE singleton = 1")
                let eventType = "cluster.node.reset"
                let event = EventRecord(
                    id: UUID().uuidString.lowercased(), timestamp: ISO8601DateFormatter().string(from: now),
                    severity: .info, type: eventType, source: "cluster", projectID: nil, serviceName: nil,
                    runtimeAdapter: nil, message: eventType, payloadJSONRedacted: try StateJSON.encode([
                        "clusterOperationUUID": reset.id.uuidString.lowercased(), "nodeUUID": reset.nodeUUID.uuidString.lowercased()
                    ])
                )
                try EventLedger.insert(event.redacted(), on: connection)
            }
        }
    }

    package func awaitingRunProofAck() throws -> Bool {
        try store.withValidatedConnection(readOnly: true) { connection in
            guard let reset = try Self.status(connection), !reset.completed else { return false }
            return try Self.awaitingRunProofAck(reset, on: connection)
        }
    }

    static func awaitingRunProofAck(_ reset: Reset, on connection: SQLiteConnection) throws -> Bool {
        guard let digest = reset.removalProofSHA256 else { return false }
        return try connection.query("""
            SELECT 1 FROM operation_ledger WHERE id = ? AND plan_hash = ? AND status = 'pending'
            """, bindings: [.text(runProofDeliveryID(reset.id)), .text(digest)]) == [["1"]]
    }

    private static func requireRunProofDelivery(_ reset: Reset, on connection: SQLiteConnection) throws {
        guard let digest = reset.removalProofSHA256 else { throw ClusterWorkerResetError.removalAuthorityMismatch }
        let stamp = ISO8601DateFormatter().string(from: Date())
        try connection.run("""
            INSERT INTO operation_ledger (id, created_at, updated_at, planned_action_type, status, idempotency_key, plan_hash, payload_json_redacted)
            VALUES (?, ?, ?, 'cluster.worker.reset.run-delivery', 'pending', ?, ?, '{}')
            ON CONFLICT(id) DO NOTHING
            """, bindings: [.text(runProofDeliveryID(reset.id)), .text(stamp), .text(stamp), key(reset.id), .text(digest)])
    }

    package func runRemovalAbsenceTargets(
        _ reset: Reset, references: [ClusterRunRemovalProof.Reference]
    ) throws -> [ClusterRunRemovalProof.Reference] {
        try ClusterRunRemovalProof.requireSortedReferences(references)
        return try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                let current = try pendingPlan(for: reset, on: connection)
                guard try Self.awaitingRunProofAck(reset, on: connection) else { throw ClusterWorkerResetError.confirmationMismatch }
                return try references.filter {
                    try ClusterWorkerRunJournal.permitsRemovalAbsenceProbe($0, member: current.membership, on: connection)
                }
            }
        }
    }

    package func verifyRunRemovalAbsence(
        _ reset: Reset, reference: ClusterRunRemovalProof.Reference, inventory: RuntimeInventory, now: Date = Date()
    ) throws -> ClusterWorkerRunJournal.Receipt {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                let current = try pendingPlan(for: reset, on: connection)
                guard try Self.awaitingRunProofAck(reset, on: connection) else { throw ClusterWorkerResetError.confirmationMismatch }
                return try ClusterWorkerRunJournal.removalAbsenceReceipt(reference, inventory: inventory,
                    member: current.membership, on: connection, now: now)
            }
        }
    }

    package func prepareRunRemovalProof(
        _ reset: Reset, references: [ClusterRunRemovalProof.Reference], inventory: RuntimeInventory?,
        fencedAbsence: [ClusterRunRemovalProof.Reference: ClusterWorkerRunJournal.Receipt] = [:], now: Date = Date()
    ) throws -> ClusterRunRemovalProof {
        try ClusterRunRemovalProof.requireSortedReferences(references)
        return try store.withValidatedConnection { connection in
            try connection.transaction {
                let current = try pendingPlan(for: reset, on: connection)
                guard let digest = reset.removalProofSHA256 else { throw ClusterWorkerResetError.removalAuthorityMismatch }
                if let proof = try Self.readRunRemovalProof(reset, on: connection) {
                    try proof.requireRequestedRuns(references)
                    return proof
                }
                guard try Self.awaitingRunProofAck(reset, on: connection) else { throw ClusterWorkerResetError.confirmationMismatch }
                try Self.requireSecretsRevoked(current.membership, on: connection)
                let retired = try ClusterWorkerRunJournal(store: store).finishResetRuns(current.membership, inventory: inventory,
                    on: connection, now: now, recordFinished: false)
                guard Set(fencedAbsence.keys).isSubset(of: Set(references)) else { throw ClusterWorkerResetError.confirmationMismatch }
                let byReference = Dictionary(uniqueKeysWithValues: retired.map { ($0.reference, $0.receipt) })
                let receipts = try references.compactMap { reference -> ClusterRunRemovalProof.Run? in
                    if let receipt = byReference[reference.receiptKey] { return .init(reference: reference, receipt: receipt) }
                    if let completed = try ClusterWorkerRunJournal.completedRemovalRun(reference, member: current.membership, on: connection) {
                        return completed
                    }
                    if let receipt = fencedAbsence[reference] {
                        guard let scope = reference.nativeScope, receipt.finishedAtMilliseconds >= scope.dispatchDeadlineMilliseconds,
                              receipt.exit == nil, receipt.absenceSHA256.wholeMatch(of: /[0-9a-f]{64}/) != nil,
                              try ClusterWorkerRunJournal.permitsRemovalAbsenceProbe(reference, member: current.membership, on: connection) else {
                            throw ClusterWorkerResetError.cleanupIncomplete
                        }
                        return .init(reference: reference, receipt: receipt)
                    }
                    guard try !ClusterWorkerRunJournal.permitsRemovalAbsenceProbe(reference, member: current.membership, on: connection) else {
                        throw ClusterWorkerResetError.cleanupIncomplete
                    }
                    return nil
                }
                let proof = ClusterRunRemovalProof(removalUUID: reset.id, workerUUID: reset.nodeUUID, removalSHA256: digest, runs: receipts)
                try Self.saveRunRemovalProof(proof, on: connection, now: now)
                return proof
            }
        }
    }

    package func acknowledgeRunRemovalProof(_ proof: ClusterRunRemovalProof, reset: Reset) throws {
        try store.withValidatedConnection { connection in
            try connection.transaction {
                guard try Self.status(connection) == reset, try Self.readRunRemovalProof(reset, on: connection) == proof else {
                    throw ClusterWorkerResetError.confirmationMismatch
                }
                try connection.run("""
                    UPDATE operation_ledger SET status = 'acknowledged' WHERE id = ? AND plan_hash = ?
                    """, bindings: [.text(Self.runProofDeliveryID(reset.id)), .text(proof.removalSHA256)])
                guard try connection.query("SELECT changes()") == [["1"]] else { throw ClusterWorkerResetError.confirmationMismatch }
            }
        }
    }

    package func runRemovalProof(for removal: ClusterWorkerRemovalIntent) throws -> ClusterRunRemovalProof? {
        try removal.validate()
        return try store.withValidatedConnection(readOnly: true) { connection in
            guard let reset = try Self.status(connection), reset.id == removal.id,
                  reset.clusterUUID == removal.clusterUUID, reset.nodeUUID == removal.workerUUID,
                  reset.removalProofSHA256 == (try removal.proofSHA256()) else { return nil }
            guard let proof = try Self.readRunRemovalProof(reset, on: connection) else { return nil }
            try proof.requireRemoval(removal)
            return proof
        }
    }

    private static func readRunRemovalProof(_ reset: Reset, on connection: SQLiteConnection) throws -> ClusterRunRemovalProof? {
        guard let row = try connection.query("""
            SELECT planned_action_type, plan_hash, idempotency_key,
                   CASE WHEN length(CAST(payload_json_redacted AS BLOB)) <= 524288 THEN payload_json_redacted END
            FROM operation_ledger WHERE id = ?
            """, bindings: [.text(runRemovalLedgerID(reset.id))]).first else { return nil }
        guard row[0] == "cluster.worker.reset.runs", let digest = reset.removalProofSHA256, row[1] == digest,
              row[2] == reset.id.uuidString.lowercased(), let payload = row[3] else {
            throw ClusterWorkerResetError.removalAuthorityMismatch
        }
        let proof = try JSONDecoder().decode(ClusterRunRemovalProof.self, from: Data(payload.utf8))
        guard try ControlPlaneCanonicalJSON.encode(proof) == Data(payload.utf8),
              proof.removalUUID == reset.id, proof.workerUUID == reset.nodeUUID, proof.removalSHA256 == digest else {
            throw ClusterWorkerResetError.removalAuthorityMismatch
        }
        return proof
    }

    private static func runProofDeliveryID(_ id: UUID) -> String { "cluster-worker-reset-run-delivery:\(id.uuidString.lowercased())" }

    private static func saveRunRemovalProof(_ proof: ClusterRunRemovalProof, on connection: SQLiteConnection, now: Date) throws {
        let stamp = ISO8601DateFormatter().string(from: now)
        let payload = try ControlPlaneCanonicalJSON.encode(proof)
        guard payload.count <= 524_288 else { throw ClusterWorkerResetError.cleanupIncomplete }
        try connection.run("""
            INSERT INTO operation_ledger (id, created_at, updated_at, planned_action_type, status, idempotency_key, plan_hash, payload_json_redacted)
            VALUES (?, ?, ?, 'cluster.worker.reset.runs', 'recorded', ?, ?, ?)
            """, bindings: [.text(runRemovalLedgerID(proof.removalUUID)), .text(stamp), .text(stamp), key(proof.removalUUID),
                .text(proof.removalSHA256), .text(String(decoding: payload, as: UTF8.self))])
    }

    private static func runRemovalLedgerID(_ id: UUID) -> String { "cluster-worker-reset-runs:\(id.uuidString.lowercased())" }

    private func pendingPlan(for reset: Reset, on connection: SQLiteConnection) throws -> Plan {
        guard !reset.completed, try Self.status(connection) == reset else { throw ClusterWorkerResetError.confirmationMismatch }
        let current = try plan(on: connection)
        guard current.membership.clusterUUID == reset.clusterUUID, current.membership.nodeUUID == reset.nodeUUID,
              try current.sha256() == reset.planSHA256 else { throw ClusterWorkerResetError.confirmationMismatch }
        return current
    }

    private func plan(on connection: SQLiteConnection) throws -> Plan {
        guard let member = try Self.membership(connection) else { throw ClusterWorkerResetError.workerRequired }
        let rows = try connection.query("""
            SELECT id, resource_identifier, resource_type, project_id, service_name, runtime_adapter,
                   created_at, observed_at, cleanup_eligible, metadata_json_redacted, identity_version,
                   resource_uuid, resource_generation, project_resource_uuid, project_generation,
                   provider_generation, fencing_token, placement_id, placement_epoch
            FROM ownership_records WHERE resource_type = 'container' AND node_uuid = ?
            ORDER BY resource_uuid, resource_identifier LIMIT ?
            """, bindings: [Self.key(member.nodeUUID), .int(RuntimeInventoryLimits.maximumContainers + 1)])
        guard rows.count <= RuntimeInventoryLimits.maximumContainers else { throw ClusterWorkerResetError.cleanupIncomplete }
        let placements = try rows.map { row -> Target in
            let record = try ownershipRecord(from: Array(row.prefix(17)))
            guard let project = record.projectID, project.hasPrefix("project-"), let service = record.serviceName,
                  let projectUUID = record.projectResourceUUID.flatMap(UUID.init(uuidString:)),
                  HostwrightResourceUUID.isValid(record.resourceUUID), HostwrightResourceUUID.isValid(record.fencingToken),
                  record.projectGeneration > 0, record.providerGeneration > 0,
                  let provider = RuntimeProviderBinding.stableID(for: record.runtimeAdapter),
                  let placement = row[17], let epoch = row[18].flatMap(Int64.init),
                  let identity = OwnershipRepository.runtimeHintIdentity(for: record, projectName: String(project.dropFirst("project-".count)),
                                                                    serviceName: service) else {
                throw ClusterWorkerResetError.cleanupIncomplete
            }
            try Self.requirePlacement(placement, epoch: epoch, project: projectUUID, service: service, member: member, on: connection)
            let ownership = RuntimeInventoryOwnershipEvidence(
                resourceUUID: record.resourceUUID, projectUUID: projectUUID.uuidString.lowercased(),
                resourceGeneration: record.resourceGeneration, projectGeneration: record.projectGeneration,
                providerID: provider, providerGeneration: record.providerGeneration, fencingToken: record.fencingToken
            )
            return Target(projectName: identity.projectName, serviceName: service, instanceName: identity.instanceName,
                          resourceIdentifier: record.resourceIdentifier, ownership: ownership, placementID: placement, placementEpoch: epoch)
        }
        let runs = try ClusterWorkerRunJournal.resetWork(member, on: connection)
        let targets = (placements + runs.targets).sorted {
            ($0.ownership.resourceUUID, $0.resourceIdentifier) < ($1.ownership.resourceUUID, $1.resourceIdentifier)
        }
        guard targets.count <= RuntimeInventoryLimits.maximumContainers,
              Set(targets.map(\.ownership.resourceUUID)).count == targets.count,
              Set(targets.map(\.resourceIdentifier)).count == targets.count else { throw ClusterWorkerResetError.cleanupIncomplete }
        return Plan(membership: member, targets: targets, runSecrets: runs.secrets.isEmpty ? nil : runs.secrets)
    }

    private static func requirePlacement(
        _ placement: String, epoch: Int64, project: UUID, service: String, member: Membership, on connection: SQLiteConnection
    ) throws {
        let rows = try connection.query("""
            SELECT DISTINCT inputs.cluster_uuid, inputs.control_node_uuid, json_extract(replica.value, '$.replicaIndex')
            FROM cluster_accepted_assignments assignment
            JOIN cluster_assignment_recovery_inputs inputs USING (assignment_uuid)
            JOIN json_each(inputs.placement_map_json, '$.replicas') replica
            WHERE assignment.project_uuid = ? AND inputs.node_uuid = ? AND assignment.cluster_uuid = inputs.cluster_uuid
                AND lower(json_extract(inputs.placement_map_json, '$.projectUUID')) = assignment.project_uuid
                AND lower(json_extract(replica.value, '$.nodeUUID')) = inputs.node_uuid
                AND json_type(replica.value, '$.replicaIndex') = 'integer'
                AND json_extract(replica.value, '$.serviceName') = ? AND json_extract(replica.value, '$.epoch') = ?
            LIMIT ?
            """, bindings: [
                key(project), key(member.nodeUUID), .text(service), .int64(epoch), .int(RuntimeInventoryLimits.maximumContainers + 1)
            ])
        guard rows.count <= RuntimeInventoryLimits.maximumContainers else { throw ClusterWorkerResetError.cleanupIncomplete }
        let matching = rows.filter { row in
            guard let replica = row[2].flatMap(Int.init), replica >= 0 else { return false }
            let identifier = [project.uuidString.lowercased(), service, String(replica),
                              member.nodeUUID.uuidString.lowercased(), String(epoch)].joined(separator: ":")
            return HostwrightResourceUUID.legacy(kind: "cluster-placement", identifier: identifier) == placement
        }
        guard matching.count == 1, matching[0][0] == member.clusterUUID.uuidString.lowercased(),
              matching[0][1] == member.controlNodeUUID.uuidString.lowercased() else { throw ClusterWorkerResetError.cleanupIncomplete }
    }

    private static func nextSecretBinding(_ member: Membership, on connection: SQLiteConnection) throws -> ClusterSecretBindingScope? {
        guard let row = try connection.query("""
            SELECT binding.assignment_uuid, accepted.project_uuid, binding.workload_uuid, binding.generation,
                   binding.service_name, binding.name, binding.binding_uuid, inputs.control_node_uuid
            FROM cluster_secret_bindings binding
            JOIN cluster_assignment_recovery_inputs inputs USING (assignment_uuid)
            JOIN cluster_accepted_assignments accepted USING (assignment_uuid, cluster_uuid)
            WHERE inputs.cluster_uuid = ? AND inputs.node_uuid = ? AND binding.phase != 'revoked'
            ORDER BY binding.binding_uuid LIMIT 1
            """, bindings: [key(member.clusterUUID), key(member.nodeUUID)]).first else { return nil }
        guard let assignment = row[0].flatMap(UUID.init(uuidString:)), let project = row[1].flatMap(UUID.init(uuidString:)),
              let workload = row[2].flatMap(UUID.init(uuidString:)), let generation = row[3].flatMap(Int.init),
              let service = row[4], let name = row[5], row[7] == member.controlNodeUUID.uuidString.lowercased() else {
            throw ClusterWorkerResetError.cleanupIncomplete
        }
        let scope = try ClusterSecretBindingScope(
            assignmentUUID: assignment, projectUUID: project, nodeUUID: member.nodeUUID, workloadUUID: workload,
            generation: generation, serviceName: service, name: name
        )
        guard row[6] == scope.bindingUUID.uuidString.lowercased() else { throw ClusterWorkerResetError.cleanupIncomplete }
        return scope
    }

    private static func requireSecretsRevoked(_ member: Membership, on connection: SQLiteConnection) throws {
        try requireReplicaSecretsRevoked(member, on: connection)
        guard try connection.query("""
            SELECT 1 FROM cluster_ephemeral_run_secrets secret JOIN cluster_ephemeral_runs run USING (operation_uuid)
            WHERE run.node_uuid = ? AND secret.phase != 'revoked' LIMIT 1
            """, bindings: [key(member.nodeUUID)]).isEmpty else { throw ClusterWorkerResetError.cleanupIncomplete }
    }

    private static func requireReplicaSecretsRevoked(_ member: Membership, on connection: SQLiteConnection) throws {
        guard try connection.query("""
            SELECT 1 FROM cluster_secret_bindings binding JOIN cluster_assignment_recovery_inputs inputs USING (assignment_uuid)
            WHERE inputs.cluster_uuid = ? AND inputs.node_uuid = ? AND binding.phase != 'revoked' LIMIT 1
            """, bindings: [key(member.clusterUUID), key(member.nodeUUID)]).isEmpty else { throw ClusterWorkerResetError.cleanupIncomplete }
    }

    private static func membership(_ connection: SQLiteConnection) throws -> Membership? {
        guard let row = try connection.query("""
            SELECT cluster_uuid, node_uuid, control_node_uuid, membership_epoch, certificate_generation, ca_certificate_sha256,
                   credential_owner_uuid, server_certificate_sha256, client_certificate_sha256, ca_der_base64
            FROM cluster_membership WHERE singleton = 1 AND NOT EXISTS (SELECT 1 FROM cluster_identity)
            """).first else { return nil }
        guard let cluster = row[0].flatMap(UUID.init(uuidString:)), let node = row[1].flatMap(UUID.init(uuidString:)),
              let control = row[2].flatMap(UUID.init(uuidString:)), let epoch = row[3].flatMap(Int64.init),
              let generation = row[4].flatMap(Int64.init), let authority = row[5], let owner = row[6].flatMap(UUID.init(uuidString:)),
              let server = row[7], let client = row[8], server != client,
              let der = row[9].flatMap({ Data(base64Encoded: $0) }), !der.isEmpty,
              SHA256.hash(data: der).map({ String(format: "%02x", $0) }).joined() == authority else {
            throw ClusterWorkerResetError.workerRequired
        }
        return Membership(clusterUUID: cluster, nodeUUID: node, controlNodeUUID: control, epoch: epoch, generation: generation,
                          authoritySHA256: authority, owner: owner, serverSHA256: server, clientSHA256: client)
    }

    static func status(_ connection: SQLiteConnection) throws -> Reset? {
        guard let row = try connection.query("""
            SELECT reset_uuid, cluster_uuid, node_uuid, plan_sha256, removal_proof_sha256, completed
            FROM cluster_worker_reset WHERE singleton = 1
            """).first else { return nil }
        guard let id = row[0].flatMap(UUID.init(uuidString:)), let cluster = row[1].flatMap(UUID.init(uuidString:)),
              let node = row[2].flatMap(UUID.init(uuidString:)), let sha = row[3] else { throw ClusterWorkerResetError.cleanupIncomplete }
        return Reset(id: id, clusterUUID: cluster, nodeUUID: node, planSHA256: sha, removalProofSHA256: row[4], completed: row[5] == "1")
    }

    private static func key(_ id: UUID) -> SQLiteValue { .text(id.uuidString.lowercased()) }

    private static func digest<T: Encodable>(_ value: T) throws -> String {
        SHA256.hash(data: try ControlPlaneCanonicalJSON.encode(value)).map { String(format: "%02x", $0) }.joined()
    }
}
