import CryptoKit
import Foundation
import HostwrightControlPlane

package enum ClusterRestoreInventoryError: Error, Equatable, Sendable, StateTransactionPreservedError {
    case recoveryUnavailable, invalidWorker, invalidPage, receiptConflict
}

package struct ClusterRestoreInventoryRequest: Codable, Equatable, Sendable {
    package let recoveryUUID: UUID
    package let clusterUUID: UUID
    package let controlNodeUUID: UUID
    package let workerNodeUUID: UUID
    package let afterProjectUUID: UUID?

    package init(
        recoveryUUID: UUID, clusterUUID: UUID, controlNodeUUID: UUID, workerNodeUUID: UUID, afterProjectUUID: UUID? = nil
    ) {
        self.recoveryUUID = recoveryUUID
        self.clusterUUID = clusterUUID
        self.controlNodeUUID = controlNodeUUID
        self.workerNodeUUID = workerNodeUUID
        self.afterProjectUUID = afterProjectUUID
    }
}

package struct ClusterRestoreInventoryPage: Codable, Equatable, Sendable {
    package static let maximumBindings = 64
    package static let maximumEncodedBytes = 32 * 1024
    package let request: ClusterRestoreInventoryRequest
    package let workerMembershipEpoch: Int64
    package let entries: [ClusterAssignmentBinding]
    package let nextProjectUUID: UUID?

    package init(
        request: ClusterRestoreInventoryRequest, workerMembershipEpoch: Int64,
        entries: [ClusterAssignmentBinding], nextProjectUUID: UUID?
    ) throws {
        self.request = request
        self.workerMembershipEpoch = workerMembershipEpoch
        self.entries = entries
        self.nextProjectUUID = nextProjectUUID
        try validate()
    }

    package init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            request: fields.decode(ClusterRestoreInventoryRequest.self, forKey: .request),
            workerMembershipEpoch: fields.decode(Int64.self, forKey: .workerMembershipEpoch),
            entries: fields.decode([ClusterAssignmentBinding].self, forKey: .entries),
            nextProjectUUID: fields.decodeIfPresent(UUID.self, forKey: .nextProjectUUID)
        )
    }

    fileprivate func validate() throws {
        guard request.controlNodeUUID != request.workerNodeUUID,
              (1..<Int64.max).contains(workerMembershipEpoch), entries.count <= Self.maximumBindings,
              !entries.isEmpty || request.afterProjectUUID == nil,
              Set(entries.map(\.assignmentUUID)).count == entries.count,
              Set(entries.map(\.fencingToken)).count == entries.count else {
            throw ClusterRestoreInventoryError.invalidPage
        }
        var previous = request.afterProjectUUID.map(Self.key) ?? ""
        for binding in entries {
            let project = Self.key(binding.projectUUID)
            guard project > previous, binding.generation < Int64.max else {
                throw ClusterRestoreInventoryError.invalidPage
            }
            previous = project
        }
        if let nextProjectUUID {
            guard entries.count == Self.maximumBindings, nextProjectUUID == entries.last?.projectUUID else {
                throw ClusterRestoreInventoryError.invalidPage
            }
        }
    }

    private static func key(_ value: UUID) -> String { value.uuidString.lowercased() }
}

package struct ClusterRestoreInventoryRepository: Sendable {
    package struct DialTarget: Equatable, Sendable {
        package let request: ClusterRestoreInventoryRequest
        package let membershipEpoch: Int64
        package let authorityGeneration: Int64
        package let authoritySHA256: String
        package let address: String
        package let serverSHA256: String
        package let existingControlLeaf: ClusterControlLeafRenewalRepository.Credential?
    }

    private let store: SQLiteStateStore

    package init(store: SQLiteStateStore) { self.store = store }

    package func pendingRequests(after node: UUID? = nil, limit: Int = 16, now: Date = Date()) throws -> [ClusterRestoreInventoryRequest] {
        guard (1...16).contains(limit), let timestamp = ClusterNodeRepository.milliseconds(now) else {
            throw ClusterRestoreInventoryError.invalidWorker
        }
        return try store.withValidatedConnection(readOnly: true) { connection in
            let rows = try connection.query("""
                SELECT identity.recovery_uuid, identity.cluster_uuid, identity.control_node_uuid,
                       worker.node_uuid, receipt.next_project_uuid
                FROM cluster_identity identity
                JOIN cluster_nodes control ON control.node_uuid = identity.control_node_uuid
                    AND control.role = 'control' AND control.revoked_at_ms IS NULL
                    AND control.certificate_generation = identity.certificate_generation
                JOIN cluster_nodes worker ON worker.role = 'worker' AND worker.revoked_at_ms IS NULL
                    AND worker.requires_reauthorization = 1 AND worker.certificate_generation = identity.certificate_generation
                    AND worker.server_certificate_sha256 IS NOT NULL AND worker.leaf_expires_at_ms > ?
                LEFT JOIN cluster_recovery_worker_receipts receipt ON receipt.node_uuid = worker.node_uuid
                    AND receipt.recovery_uuid = identity.recovery_uuid
                WHERE identity.singleton = 1 AND identity.recovery_hold = 1 AND worker.node_uuid > ?
                    AND (receipt.node_uuid IS NULL OR receipt.next_project_uuid IS NOT NULL)
                ORDER BY worker.node_uuid LIMIT ?
                """, bindings: [.int64(timestamp), .text(node.map(key) ?? ""), .int(limit)])
            return try rows.map { row in
                let cursor = row[4].flatMap(UUID.init(uuidString:))
                guard let recovery = row[0].flatMap(UUID.init(uuidString:)), let cluster = row[1].flatMap(UUID.init(uuidString:)),
                      let control = row[2].flatMap(UUID.init(uuidString:)), let worker = row[3].flatMap(UUID.init(uuidString:)),
                      row[4] == nil || cursor != nil else { throw ClusterRestoreInventoryError.receiptConflict }
                return .init(recoveryUUID: recovery, clusterUUID: cluster, controlNodeUUID: control, workerNodeUUID: worker, afterProjectUUID: cursor)
            }
        }
    }

    package func dialTarget(for request: ClusterRestoreInventoryRequest, now: Date = Date()) throws -> DialTarget {
        guard let timestamp = ClusterNodeRepository.milliseconds(now) else { throw ClusterRestoreInventoryError.invalidWorker }
        let cursor = request.afterProjectUUID.map { SQLiteValue.text(key($0)) } ?? .null
        return try store.withValidatedConnection(readOnly: true) { connection in
            let row = try connection.query("""
                SELECT identity.membership_epoch, identity.certificate_generation, identity.ca_certificate_sha256,
                       worker.address, worker.server_certificate_sha256, leaf.owner_uuid, leaf.certificates_json, leaf.expires_at_ms
                FROM cluster_identity identity
                JOIN cluster_nodes control ON control.node_uuid = identity.control_node_uuid
                    AND control.role = 'control' AND control.revoked_at_ms IS NULL
                    AND control.certificate_generation = identity.certificate_generation
                JOIN cluster_nodes worker ON worker.node_uuid = ? AND worker.role = 'worker' AND worker.revoked_at_ms IS NULL
                    AND worker.requires_reauthorization = 1 AND worker.certificate_generation = identity.certificate_generation
                    AND worker.leaf_expires_at_ms > ?
                LEFT JOIN cluster_recovery_worker_receipts receipt ON receipt.node_uuid = worker.node_uuid
                    AND receipt.recovery_uuid = identity.recovery_uuid
                LEFT JOIN cluster_control_leaf_credentials leaf ON leaf.state = 'active' AND leaf.expires_at_ms > ?
                    AND leaf.authority_generation = identity.certificate_generation AND leaf.authority_sha256 = identity.ca_certificate_sha256
                WHERE identity.singleton = 1 AND identity.recovery_hold = 1 AND identity.recovery_uuid = ?
                    AND identity.cluster_uuid = ? AND identity.control_node_uuid = ?
                    AND ((receipt.node_uuid IS NULL AND ? IS NULL) OR receipt.next_project_uuid = ?)
                """, bindings: [
                    .text(key(request.workerNodeUUID)), .int64(timestamp), .int64(timestamp), .text(key(request.recoveryUUID)),
                    .text(key(request.clusterUUID)), .text(key(request.controlNodeUUID)), cursor, cursor
                ]).first
            guard let row, let epoch = row[0].flatMap(Int64.init), let generation = row[1].flatMap(Int64.init),
                  let authority = row[2], let address = row[3], let server = row[4] else {
                throw ClusterRestoreInventoryError.recoveryUnavailable
            }
            let existing: ClusterControlLeafRenewalRepository.Credential?
            if let owner = row[5].flatMap(UUID.init(uuidString:)), let certificates = row[6], let expiry = row[7].flatMap(Int64.init) {
                existing = .init(owner: owner, certificatesJSON: certificates, expiresAtMilliseconds: expiry)
            } else {
                guard row[5...7].allSatisfy({ $0 == nil }) else { throw ClusterRestoreInventoryError.receiptConflict }
                existing = nil
            }
            return DialTarget(request: request, membershipEpoch: epoch, authorityGeneration: generation, authoritySHA256: authority,
                              address: address, serverSHA256: server, existingControlLeaf: existing)
        }
    }

    // The caller correlates the reply to its request on a dedicated recovery-inventory session.
    // The peer describes the TLS server certificate verified on that connection.
    package func record(
        _ page: ClusterRestoreInventoryPage, expected request: ClusterRestoreInventoryRequest,
        authenticatedWorker peer: ClusterNodeRepository.AuthenticatedWorker, now: Date = Date()
    ) throws {
        try page.validate()
        guard page.request == request else { throw ClusterRestoreInventoryError.invalidPage }
        guard peer.clusterUUID == request.clusterUUID, peer.nodeUUID == request.workerNodeUUID,
              case .server(let leaf) = peer.presentedLeaf, let timestamp = ClusterNodeRepository.milliseconds(now) else {
            throw ClusterRestoreInventoryError.invalidWorker
        }
        let canonical = try ControlPlaneCanonicalJSON.encode(page)
        guard canonical.count <= ClusterRestoreInventoryPage.maximumEncodedBytes else {
            throw ClusterRestoreInventoryError.invalidPage
        }
        let digest = SHA256.hash(data: canonical).map { String(format: "%02x", $0) }.joined()
        let scope: [SQLiteValue] = [.text(key(request.workerNodeUUID)), .text(key(request.recoveryUUID))]
        try store.withValidatedConnection { connection in
            try connection.transaction {
                try requireWorker(request, peer: peer, leaf: leaf, timestamp: timestamp, on: connection)
                if let receipt = try connection.query("""
                    SELECT node_membership_epoch, next_project_uuid, last_page_sha256
                    FROM cluster_recovery_worker_receipts WHERE node_uuid = ? AND recovery_uuid = ?
                    """, bindings: scope).first {
                    guard receipt[0] == String(page.workerMembershipEpoch) else { throw ClusterRestoreInventoryError.receiptConflict }
                    if receipt[2] == digest { return }
                    guard let cursor = receipt[1], cursor == request.afterProjectUUID.map(key) else {
                        throw ClusterRestoreInventoryError.receiptConflict
                    }
                } else if request.afterProjectUUID != nil {
                    throw ClusterRestoreInventoryError.receiptConflict
                }
                for binding in page.entries { try recordFloor(binding, node: request.workerNodeUUID, on: connection) }
                try connection.run("""
                    INSERT INTO cluster_recovery_worker_receipts (
                        node_uuid, recovery_uuid, node_membership_epoch, next_project_uuid, last_page_sha256
                    ) VALUES (?, ?, ?, ?, ?)
                    ON CONFLICT(node_uuid) DO UPDATE SET recovery_uuid = excluded.recovery_uuid,
                        node_membership_epoch = excluded.node_membership_epoch, next_project_uuid = excluded.next_project_uuid,
                        last_page_sha256 = excluded.last_page_sha256
                    """, bindings: scope + [.int64(page.workerMembershipEpoch), page.nextProjectUUID.map { .text(key($0)) } ?? .null, .text(digest)])
                try EventLedger.insertRestoreInventoryTrace(request, recordedBy: request.controlNodeUUID, timestamp: now, on: connection)
            }
        }
    }

    private func requireWorker(
        _ request: ClusterRestoreInventoryRequest, peer: ClusterNodeRepository.AuthenticatedWorker,
        leaf: String, timestamp: Int64, on connection: SQLiteConnection
    ) throws {
        guard let identity = try connection.query("""
            SELECT identity.ca_certificate_sha256, identity.certificate_generation
            FROM cluster_identity identity
            JOIN cluster_nodes control ON control.node_uuid = identity.control_node_uuid
                AND control.role = 'control' AND control.revoked_at_ms IS NULL
                AND control.certificate_generation = identity.certificate_generation
            WHERE identity.singleton = 1 AND identity.recovery_hold = 1 AND identity.recovery_uuid = ?
                AND identity.cluster_uuid = ? AND identity.control_node_uuid = ?
            """, bindings: [.text(key(request.recoveryUUID)), .text(key(request.clusterUUID)), .text(key(request.controlNodeUUID))]).first else {
            throw ClusterRestoreInventoryError.recoveryUnavailable
        }
        guard identity == [peer.authoritySHA256, String(peer.certificateGeneration)],
              try connection.query("""
                SELECT 1 FROM cluster_nodes
                WHERE node_uuid = ? AND role = 'worker' AND revoked_at_ms IS NULL AND requires_reauthorization = 1
                  AND certificate_generation = ? AND leaf_expires_at_ms > ? AND server_certificate_sha256 = ?
                """, bindings: [.text(key(request.workerNodeUUID)), .int64(peer.certificateGeneration), .int64(timestamp), .text(leaf)]) == [["1"]] else {
            throw ClusterRestoreInventoryError.invalidWorker
        }
    }

    private func recordFloor(_ binding: ClusterAssignmentBinding, node: UUID, on connection: SQLiteConnection) throws {
        let scope: [SQLiteValue] = [.text(key(node)), .text(key(binding.projectUUID))]
        let token = key(binding.fencingToken)
        let id = key(binding.assignmentUUID)
        let generation = String(binding.generation)
        let identity: [SQLiteValue] = [.text(id), .text(token)] + scope + [.int64(binding.generation)]
        let committed = try connection.query("""
            SELECT assignment_uuid, fencing_token, node_uuid, project_uuid, generation,
                   manifest_sha256, slice_sha256, node_plan_sha256
            FROM cluster_assignments
            WHERE assignment_uuid = ? OR fencing_token = ? OR (node_uuid = ? AND project_uuid = ? AND generation = ?)
            UNION ALL
            SELECT assignment_uuid, fencing_token, source_node_uuid, project_uuid, generation,
                   manifest_sha256, placement_map_sha256, stop_plan_sha256
            FROM cluster_superseded_stops
            WHERE assignment_uuid = ? OR fencing_token = ? OR (source_node_uuid = ? AND project_uuid = ? AND generation = ?)
            """, bindings: identity + identity)
        let expected: [String?] = [id, token, key(node), key(binding.projectUUID), generation, binding.manifestSHA256,
                                   binding.placementMapSHA256, binding.nodePlanSHA256]
        guard committed.allSatisfy({ $0 == expected }) else { throw ClusterRestoreInventoryError.receiptConflict }

        let prior = try connection.query("""
            SELECT node_uuid, project_uuid, generation, fencing_token FROM cluster_recovery_generation_floors
            WHERE (node_uuid = ? AND project_uuid = ?) OR fencing_token = ?
            """, bindings: scope + [.text(token)])
        if let floor = prior.first {
            guard prior.count == 1, floor[0] == key(node), floor[1] == key(binding.projectUUID),
                  let priorGeneration = floor[2].flatMap(Int64.init) else {
                throw ClusterRestoreInventoryError.receiptConflict
            }
            if priorGeneration == binding.generation {
                guard floor[3] == token else { throw ClusterRestoreInventoryError.receiptConflict }
                return
            }
            guard priorGeneration < binding.generation, floor[3] != token else {
                throw ClusterRestoreInventoryError.receiptConflict
            }
        }
        try connection.run("""
            INSERT INTO cluster_recovery_generation_floors (node_uuid, project_uuid, generation, fencing_token) VALUES (?, ?, ?, ?)
            ON CONFLICT(node_uuid, project_uuid) DO UPDATE SET generation = excluded.generation, fencing_token = excluded.fencing_token
            """, bindings: scope + [.int64(binding.generation), .text(token)])
    }

    private func key(_ value: UUID) -> String { value.uuidString.lowercased() }
}

package struct ClusterWorkerRestoreInventoryRepository: Sendable {
    private let store: SQLiteStateStore

    package init(store: SQLiteStateStore) { self.store = store }

    // The listener verifies a dedicated recovery session's control proof before passing its pinned worker credential.
    package func page(
        for request: ClusterRestoreInventoryRequest, credential: ClusterWorkerMembershipRepository.Credential, now: Date = Date()
    ) throws -> ClusterRestoreInventoryPage {
        guard request.clusterUUID == credential.clusterUUID, request.controlNodeUUID == credential.controlNodeUUID,
              request.workerNodeUUID == credential.nodeUUID, let timestamp = ClusterNodeRepository.milliseconds(now),
              credential.expiresAtMilliseconds > timestamp else { throw ClusterRestoreInventoryError.invalidWorker }
        return try store.withValidatedConnection { connection in
            try connection.transaction {
                guard try ClusterWorkerMembershipRepository(store: store).workerCredential(on: connection) == credential else {
                    throw ClusterRestoreInventoryError.invalidWorker
                }
                let rows = try connection.query("""
                    SELECT accepted.assignment_uuid, accepted.project_uuid, accepted.generation, accepted.fencing_token,
                           accepted.manifest_sha256, accepted.placement_map_sha256, accepted.node_plan_sha256,
                           inputs.node_uuid, inputs.control_node_uuid, inputs.authority_sha256
                    FROM cluster_accepted_assignments accepted
                    LEFT JOIN cluster_assignment_recovery_inputs inputs USING (assignment_uuid, cluster_uuid)
                    WHERE accepted.cluster_uuid = ? AND accepted.project_uuid > ? AND NOT EXISTS (
                        SELECT 1 FROM cluster_accepted_assignments newer
                        WHERE newer.cluster_uuid = accepted.cluster_uuid AND newer.project_uuid = accepted.project_uuid
                            AND newer.generation > accepted.generation
                    )
                    ORDER BY accepted.project_uuid LIMIT ?
                    """, bindings: [
                        .text(credential.clusterUUID.uuidString.lowercased()),
                        .text(request.afterProjectUUID?.uuidString.lowercased() ?? ""),
                        .int(ClusterRestoreInventoryPage.maximumBindings + 1)
                    ])
                let bindings = try rows.prefix(ClusterRestoreInventoryPage.maximumBindings).map { row in
                    guard let id = row[0].flatMap(UUID.init(uuidString:)), let project = row[1].flatMap(UUID.init(uuidString:)),
                          let generation = row[2].flatMap(Int64.init), let fence = row[3].flatMap(UUID.init(uuidString:)),
                          let manifest = row[4], let map = row[5], let plan = row[6],
                          row[7].flatMap(UUID.init(uuidString:)) == credential.nodeUUID,
                          row[8].flatMap(UUID.init(uuidString:)) == credential.controlNodeUUID, row[9] == credential.authoritySHA256 else {
                        throw ClusterRestoreInventoryError.invalidPage
                    }
                    return try ClusterAssignmentBinding(assignmentUUID: id, projectUUID: project, generation: generation, fencingToken: fence,
                                                        manifestSHA256: manifest, placementMapSHA256: map, nodePlanSHA256: plan)
                }
                let next = rows.count > bindings.count ? bindings.last?.projectUUID : nil
                let page = try ClusterRestoreInventoryPage(request: request, workerMembershipEpoch: credential.membershipEpoch,
                                                           entries: bindings, nextProjectUUID: next)
                try EventLedger.insertRestoreInventoryTrace(request, recordedBy: credential.nodeUUID, timestamp: now, on: connection)
                return page
            }
        }
    }
}
