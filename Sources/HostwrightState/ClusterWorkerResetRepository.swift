import CryptoKit
import Foundation
import HostwrightControlPlane
import HostwrightCore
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
        package let projectName: String
        package let serviceName: String
        package let instanceName: String?
        package let resourceIdentifier: String
        package let ownership: RuntimeInventoryOwnershipEvidence
        package let placementID: String
        package let placementEpoch: Int64

        package var identity: RuntimeServiceIdentity {
            RuntimeServiceIdentity(projectName: projectName, serviceName: serviceName, instanceName: instanceName)
        }
    }

    package struct Plan: Encodable, Equatable, Sendable {
        package let membership: Membership
        package let targets: [Target]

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
        try stage(confirmation: confirmation, removal: nil)
    }

    package func stageRemoval(_ intent: ClusterWorkerRemovalIntent) throws -> Reset {
        try intent.validate()
        return try stage(confirmation: nil, removal: intent)
    }

    private func stage(confirmation: String?, removal: ClusterWorkerRemovalIntent?) throws -> Reset {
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
                    return saved
                }
                guard try connection.query("""
                    SELECT 1 FROM cluster_worker_credential_owners
                    WHERE owner_uuid = ? AND cluster_uuid = ? AND node_uuid = ? AND authority_generation = ?
                    """, bindings: [Self.key(member.owner), Self.key(member.clusterUUID), Self.key(member.nodeUUID), .int64(member.generation)]) == [["1"]]
                else { throw ClusterWorkerResetError.cleanupIncomplete }
                try Self.requireSecretsRevoked(member, on: connection)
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
                return reset
            }
        }
    }

    package func pendingPlan(for reset: Reset) throws -> Plan {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction { try pendingPlan(for: reset, on: connection) }
        }
    }

    package func credentialOwners(for reset: Reset) throws -> [CredentialOwner] {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                let current = try pendingPlan(for: reset, on: connection)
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
                _ = try pendingPlan(for: reset, on: connection)
                try connection.run("""
                    DELETE FROM cluster_worker_credential_owners
                    WHERE owner_uuid = ? AND cluster_uuid = ? AND node_uuid = ? AND authority_generation = ?
                    """, bindings: [Self.key(owner.id), Self.key(reset.clusterUUID), Self.key(reset.nodeUUID), .int64(owner.generation)])
            }
        }
    }

    package func finish(_ reset: Reset, now: Date = Date()) throws {
        try store.withValidatedConnection { connection in
            try connection.transaction {
                let current = try pendingPlan(for: reset, on: connection)
                try Self.requireSecretsRevoked(current.membership, on: connection)
                let scope = [Self.key(reset.clusterUUID), Self.key(reset.nodeUUID)]
                guard try connection.query("""
                    SELECT 1 FROM cluster_worker_credential_owners WHERE cluster_uuid = ? AND node_uuid = ? LIMIT 1
                    """, bindings: scope).isEmpty else { throw ClusterWorkerResetError.cleanupIncomplete }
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
        let targets = try rows.map { row -> Target in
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
        guard Set(targets.map(\.ownership.resourceUUID)).count == targets.count else { throw ClusterWorkerResetError.cleanupIncomplete }
        return Plan(membership: member, targets: targets)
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

    private static func requireSecretsRevoked(_ member: Membership, on connection: SQLiteConnection) throws {
        guard try connection.query("""
            SELECT 1 FROM cluster_secret_bindings binding JOIN cluster_assignment_recovery_inputs inputs USING (assignment_uuid)
            WHERE inputs.cluster_uuid = ? AND inputs.node_uuid = ? AND binding.phase != 'revoked' LIMIT 1
            """, bindings: [key(member.clusterUUID), key(member.nodeUUID)]).isEmpty,
            try connection.query("""
            SELECT 1 FROM cluster_ephemeral_run_secrets secret JOIN cluster_ephemeral_runs run USING (operation_uuid)
            WHERE run.node_uuid = ? AND secret.phase != 'revoked' LIMIT 1
            """, bindings: [key(member.nodeUUID)]).isEmpty else { throw ClusterWorkerResetError.cleanupIncomplete }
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

    private static func status(_ connection: SQLiteConnection) throws -> Reset? {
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
