import CryptoKit
import Foundation
import HostwrightCore

public struct ClusterEnrollmentInvitation: Codable, Equatable, Sendable {
    public static let lifetimeMilliseconds: Int64 = 15 * 60 * 1_000
    package static let workerLeafValidity: TimeInterval = 7 * 24 * 60 * 60
    fileprivate static let rejoinReceiptLifetimeMilliseconds = Int64(workerLeafValidity) * 1_000

    public let tokenID: UUID
    public let clusterUUID: UUID
    public let controlNodeUUID: UUID
    public let workerNodeUUID: UUID
    public let nodeName: String
    public let nodeAddress: String
    public let authoritySHA256: String
    public let authorityGeneration: Int64
    public let issuedAtMilliseconds: Int64
    public let expiresAtMilliseconds: Int64
    public let rejoin: Bool?

    public var isRejoin: Bool { rejoin == true }

    package func membershipOperationUUID(epoch: Int64) throws -> UUID {
        let scope = [clusterUUID.uuidString.lowercased(), workerNodeUUID.uuidString.lowercased(),
                     String(authorityGeneration), String(epoch)].joined(separator: "/")
        guard epoch > 0, let operation = UUID(uuidString: HostwrightResourceUUID.legacy(kind: "cluster-worker-enrollment", identifier: scope)) else {
            throw StateStoreError.invalidRecord("Cannot identify the cluster enrollment event.")
        }
        return operation
    }

    init(
        tokenID: UUID, clusterUUID: UUID, controlNodeUUID: UUID, workerNodeUUID: UUID, nodeName: String,
        nodeAddress: String, authoritySHA256: String, authorityGeneration: Int64, issuedAtMilliseconds: Int64,
        expiresAtMilliseconds: Int64, rejoin: Bool? = nil
    ) {
        self.tokenID = tokenID
        self.clusterUUID = clusterUUID
        self.controlNodeUUID = controlNodeUUID
        self.workerNodeUUID = workerNodeUUID
        self.nodeName = nodeName
        self.nodeAddress = nodeAddress
        self.authoritySHA256 = authoritySHA256
        self.authorityGeneration = authorityGeneration
        self.issuedAtMilliseconds = issuedAtMilliseconds
        self.expiresAtMilliseconds = expiresAtMilliseconds
        self.rejoin = rejoin
    }

    public func isCurrent(at milliseconds: Int64) -> Bool {
        issuedAtMilliseconds >= 0
            && expiresAtMilliseconds >= Self.lifetimeMilliseconds
            && expiresAtMilliseconds - Self.lifetimeMilliseconds == issuedAtMilliseconds
            && issuedAtMilliseconds <= milliseconds && milliseconds < expiresAtMilliseconds
    }

    package var rejoinReceiptExpiresAtMilliseconds: Int64? {
        guard isRejoin, isCurrent(at: issuedAtMilliseconds) else { return nil }
        let (expires, overflow) = expiresAtMilliseconds.addingReportingOverflow(Self.rejoinReceiptLifetimeMilliseconds)
        return overflow ? nil : expires
    }

    package var dialRetryExpiresAtMilliseconds: Int64 {
        rejoinReceiptExpiresAtMilliseconds ?? expiresAtMilliseconds
    }

    package func allowsRejoinReceipt(at milliseconds: Int64) -> Bool {
        guard let expires = rejoinReceiptExpiresAtMilliseconds else { return false }
        return issuedAtMilliseconds <= milliseconds && milliseconds < expires
    }
}

package enum ClusterEnrollmentStateError: Error, Equatable, CustomStringConvertible, Sendable, StateTransactionPreservedError {
    case controlUnavailable, unavailableInvitation, unavailableName, reservationLimit, invalidReservation

    package var description: String {
        switch self {
        case .controlUnavailable: "Cluster enrollment requires an active control identity."
        case .unavailableInvitation: "The cluster invitation is expired, used, or unavailable."
        case .unavailableName: "The requested cluster node name is unavailable."
        case .reservationLimit: "The control Mac has reached its active invitation limit."
        case .invalidReservation: "The cluster invitation reservation is invalid."
        }
    }
}

package struct ClusterEnrollmentRepository: Sendable {
    package struct SignedWorker: Sendable {
        package let authorityDER: Data
        package let serverDER: Data
        package let clientDER: Data
        package let leafExpiresAtMilliseconds: Int64

        package init(authorityDER: Data, serverDER: Data, clientDER: Data, leafExpiresAtMilliseconds: Int64) throws {
            guard [authorityDER, serverDER, clientDER].allSatisfy({ (1...65_536).contains($0.count) }),
                  serverDER != clientDER, leafExpiresAtMilliseconds > 0 else {
                throw ClusterEnrollmentStateError.invalidReservation
            }
            self.authorityDER = authorityDER
            self.serverDER = serverDER
            self.clientDER = clientDER
            self.leafExpiresAtMilliseconds = leafExpiresAtMilliseconds
        }
    }

    private let store: SQLiteStateStore
    private static let admittedWorker = """
        node.role = 'worker' AND node.revoked_at_ms IS NULL AND node.requires_reauthorization = 0
        """
    private static let unresolvedRejoinReceipt = """
        token.rejoin = 1 AND lower(node.name) = token.node_name AND node.address = token.node_address
        AND node.last_heartbeat_at_ms IS NULL
        AND token.expires_at_ms <= \(Int64.max - ClusterEnrollmentInvitation.rejoinReceiptLifetimeMilliseconds)
        """

    package init(store: SQLiteStateStore) {
        self.store = store
    }

    package func workerUUID(named name: String) throws -> UUID? {
        try store.withValidatedConnection(readOnly: true) { connection in
            let rows = try connection.query(
                "SELECT node_uuid FROM cluster_nodes WHERE role = 'worker' AND lower(name) = ?",
                bindings: [.text(name.lowercased())]
            )
            guard rows.count == 1, let row = rows.first else { return nil }
            return row[0].flatMap(UUID.init(uuidString:))
        }
    }

    package func reserve(
        tokenID: UUID, secretSHA256: String, nodeName: String, nodeAddress: String?, nowMilliseconds: Int64,
        rejoin: Bool = false, expectedWorkerUUID: UUID? = nil,
        verifyAuthority: (ClusterEnrollmentInvitation) throws -> Void,
        saveSecret: () throws -> Void
    ) throws -> ClusterEnrollmentInvitation {
        let (expires, overflow) = nowMilliseconds.addingReportingOverflow(ClusterEnrollmentInvitation.lifetimeMilliseconds)
        guard !overflow, nowMilliseconds >= 0,
              !rejoin || expires <= Int64.max - ClusterEnrollmentInvitation.rejoinReceiptLifetimeMilliseconds,
              secretSHA256.wholeMatch(of: /[a-f0-9]{64}/) != nil,
              nodeName.wholeMatch(of: /[a-z0-9][a-z0-9._-]{0,252}/) != nil,
              nodeAddress.map(Self.isValidAddress) ?? rejoin, rejoin || expectedWorkerUUID == nil else {
            throw ClusterEnrollmentStateError.invalidReservation
        }
        return try store.withValidatedConnection { connection in
            let invitation = try connection.transaction {
                let authority = try activeAuthority(on: connection)
                guard nodeName != "control", try connection.query("""
                    SELECT 1 FROM cluster_join_tokens
                    WHERE node_name = ? AND expires_at_ms > ? AND used_at_ms IS NULL
                    """, bindings: [.text(nodeName), .int64(nowMilliseconds)]).isEmpty else {
                    throw ClusterEnrollmentStateError.unavailableName
                }
                let worker: UUID
                let address: String
                if rejoin {
                    let candidates = try connection.query("""
                        SELECT node.node_uuid, node.address FROM cluster_nodes AS node
                        WHERE lower(node.name) = ? AND \(Self.admittedWorker)
                          AND node.certificate_generation = ? AND node.leaf_expires_at_ms <= ?
                        """, bindings: [.text(nodeName), .int64(authority.generation), .int64(nowMilliseconds)])
                    guard candidates.count == 1, let candidate = candidates.first,
                          let workerID = candidate[0].flatMap(UUID.init(uuidString:)),
                          expectedWorkerUUID == nil || expectedWorkerUUID == workerID,
                          let selectedAddress = nodeAddress ?? candidate[1], Self.isValidAddress(selectedAddress) else {
                        throw ClusterEnrollmentStateError.unavailableName
                    }
                    worker = workerID
                    address = selectedAddress
                } else {
                    guard let nodeAddress, try connection.query(
                        "SELECT 1 FROM cluster_nodes WHERE lower(name) = ?", bindings: [.text(nodeName)]
                    ).isEmpty else {
                        throw ClusterEnrollmentStateError.unavailableName
                    }
                    worker = UUID()
                    address = nodeAddress
                }
                let active = try connection.query(
                    "SELECT COUNT(*) FROM cluster_join_tokens WHERE used_at_ms IS NULL AND expires_at_ms > ?",
                    bindings: [.int64(nowMilliseconds)]
                )
                guard let count = (active.first?.first ?? nil).flatMap(Int.init), count < 64 else {
                    throw ClusterEnrollmentStateError.reservationLimit
                }
                let invitation = ClusterEnrollmentInvitation(
                    tokenID: tokenID, clusterUUID: authority.cluster, controlNodeUUID: authority.node,
                    workerNodeUUID: worker, nodeName: nodeName, nodeAddress: address,
                    authoritySHA256: authority.fingerprint, authorityGeneration: authority.generation,
                    issuedAtMilliseconds: nowMilliseconds, expiresAtMilliseconds: expires, rejoin: rejoin ? true : nil
                )
                try verifyAuthority(invitation)
                try connection.run(
                    """
                    INSERT INTO cluster_join_tokens (
                        token_id, token_sha256, node_name, node_address, bound_node_uuid,
                        authority_sha256, authority_generation, issued_at_ms, expires_at_ms, rejoin
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    bindings: [
                        .text(tokenID.uuidString.lowercased()), .text(secretSHA256), .text(nodeName),
                        .text(address), .text(worker.uuidString.lowercased()),
                        .text(authority.fingerprint), .int64(authority.generation), .int64(nowMilliseconds), .int64(expires),
                        .int(rejoin ? 1 : 0)
                    ]
                )
                return invitation
            }
            // The committed reservation gives expiry cleanup an exact item ID even after interruption.
            try saveSecret()
            return invitation
        }
    }

    package func available(
        tokenID: UUID, nowMilliseconds: Int64
    ) throws -> (invitation: ClusterEnrollmentInvitation, secretSHA256: String) {
        try store.withValidatedConnection(readOnly: true) { connection in
            let authority = try activeAuthority(on: connection)
            return try available(tokenID: tokenID, nowMilliseconds: nowMilliseconds, authority: authority, on: connection)
        }
    }

    package func enroll(
        _ expected: ClusterEnrollmentInvitation, secretSHA256: String, nowMilliseconds: () throws -> Int64,
        consumeRejoinSecret: (() throws -> Void)? = nil,
        sign: () throws -> SignedWorker
    ) throws -> (worker: SignedWorker, membershipEpoch: Int64) {
        if expected.isRejoin, consumeRejoinSecret == nil {
            throw ClusterEnrollmentStateError.invalidReservation
        }
        return try store.withValidatedConnection { connection in
            try connection.transaction {
                let authority = try activeAuthority(on: connection)
                let startedAt = try nowMilliseconds()
                let current = try available(
                    tokenID: expected.tokenID, nowMilliseconds: startedAt, authority: authority, on: connection
                )
                guard current.invitation == expected, current.secretSHA256 == secretSHA256 else {
                    throw ClusterEnrollmentStateError.unavailableInvitation
                }
                guard authority.membershipEpoch < Int64.max else { throw ClusterEnrollmentStateError.controlUnavailable }
                let epoch = authority.membershipEpoch + 1
                let worker = try sign()
                let usedAt = try nowMilliseconds()
                guard usedAt >= startedAt, expected.isCurrent(at: usedAt) else {
                    throw ClusterEnrollmentStateError.unavailableInvitation
                }
                guard worker.leafExpiresAtMilliseconds > usedAt,
                      Self.digest(worker.authorityDER) == expected.authoritySHA256 else {
                    throw ClusterEnrollmentStateError.invalidReservation
                }
                let tokenID = expected.tokenID.uuidString.lowercased()
                try connection.run(
                    "UPDATE cluster_join_tokens SET used_at_ms = ? WHERE token_id = ?",
                    bindings: [.int64(usedAt), .text(tokenID)]
                )
                try installWorker(
                    invitation: expected, worker: worker, on: connection
                )
                try connection.run(
                    "UPDATE cluster_identity SET membership_epoch = ? WHERE singleton = 1", bindings: [.int64(epoch)]
                )
                try connection.run(
                    """
                    INSERT INTO cluster_enrollment_public_receipts (
                        token_id, membership_epoch, authority_der_base64, server_der_base64, client_der_base64
                    ) VALUES (?, ?, ?, ?, ?)
                    """,
                    bindings: [
                        .text(tokenID), .int64(epoch), .text(worker.authorityDER.base64EncodedString()),
                        .text(worker.serverDER.base64EncodedString()), .text(worker.clientDER.base64EncodedString())
                    ]
                )
                try EventLedger.insertWorkerEnrollment(expected, epoch: epoch,
                    timestamp: Date(timeIntervalSince1970: Double(usedAt) / 1_000), on: connection)
                if expected.isRejoin { try consumeRejoinSecret?() }
                return (worker, epoch)
            }
        }
    }

    private func installWorker(
        invitation: ClusterEnrollmentInvitation, worker: SignedWorker, on connection: SQLiteConnection
    ) throws {
        let nodeID = SQLiteValue.text(invitation.workerNodeUUID.uuidString.lowercased())
        let server = Self.digest(worker.serverDER)
        let client = Self.digest(worker.clientDER)
        let credentials: [SQLiteValue] = [
            .text(invitation.nodeAddress), .int64(invitation.authorityGeneration), .int64(worker.leafExpiresAtMilliseconds),
            .text(server), .text(client)
        ]
        if invitation.isRejoin {
            let previous = try connection.query("""
                SELECT server_certificate_sha256, client_certificate_sha256 FROM cluster_nodes WHERE node_uuid = ?
                """, bindings: [nodeID]).first
            guard let previous, let priorServer = previous[0], let priorClient = previous[1],
                  Set([priorServer, priorClient]).isDisjoint(with: [server, client]) else {
                throw ClusterEnrollmentStateError.invalidReservation
            }
            try connection.run("DELETE FROM cluster_control_certificate_rotations WHERE node_uuid = ?", bindings: [nodeID])
            try connection.run("""
                UPDATE cluster_nodes SET address = ?, certificate_generation = ?, leaf_expires_at_ms = ?,
                    server_certificate_sha256 = ?, client_certificate_sha256 = ?, condition = 'Unknown', versions_json = '{}',
                    capacity_sha256 = NULL, capacity_report_json = NULL, capacity_received_at_ms = NULL, last_heartbeat_at_ms = NULL
                WHERE node_uuid = ?
                """, bindings: credentials + [nodeID])
        } else {
            try connection.run("""
                INSERT INTO cluster_nodes (
                    node_uuid, name, role, condition, versions_json, address, certificate_generation,
                    leaf_expires_at_ms, server_certificate_sha256, client_certificate_sha256
                ) VALUES (?, ?, 'worker', 'Unknown', '{}', ?, ?, ?, ?, ?)
                """, bindings: [nodeID, .text(invitation.nodeName)] + credentials)
        }
    }

    package func withdraw(_ invitation: ClusterEnrollmentInvitation, removeSecret: () throws -> Void) throws {
        let key: [SQLiteValue] = [
            .text(invitation.tokenID.uuidString.lowercased()),
            .text(invitation.workerNodeUUID.uuidString.lowercased()),
            .text(invitation.nodeName), .text(invitation.nodeAddress),
            .text(invitation.authoritySHA256), .int64(invitation.authorityGeneration),
            .int64(invitation.issuedAtMilliseconds), .int64(invitation.expiresAtMilliseconds),
            .int(invitation.isRejoin ? 1 : 0),
            .text(invitation.clusterUUID.uuidString.lowercased()),
            .text(invitation.controlNodeUUID.uuidString.lowercased())
        ]
        let predicate = """
            token_id = ? AND bound_node_uuid = ? AND node_name = ? AND node_address = ?
            AND authority_sha256 = ? AND authority_generation = ? AND issued_at_ms = ?
            AND expires_at_ms = ? AND used_at_ms IS NULL AND rejoin = ?
            AND EXISTS (SELECT 1 FROM cluster_identity WHERE singleton = 1 AND cluster_uuid = ? AND control_node_uuid = ?)
            """
        try store.withValidatedConnection { connection in
            try connection.transaction {
                guard try !connection.query("SELECT 1 FROM cluster_join_tokens WHERE \(predicate)", bindings: key).isEmpty else { return }
                try removeSecret()
                try connection.run("DELETE FROM cluster_join_tokens WHERE \(predicate)", bindings: key)
            }
        }
    }

    package func invitationsForDial(
        nowMilliseconds: Int64, after cursor: UUID?, excluding acknowledged: Set<UUID>
    ) throws -> [ClusterEnrollmentInvitation] {
        guard nowMilliseconds >= 0 else { throw ClusterEnrollmentStateError.invalidReservation }
        let excluded = try JSONEncoder().encode(acknowledged.map { $0.uuidString.lowercased() }.sorted())
        return try store.withValidatedConnection(readOnly: true) { connection in
            let authority = try activeAuthority(on: connection)
            return try connection.query(
                """
                SELECT token.token_id, token.node_name, token.node_address, token.bound_node_uuid, token.issued_at_ms,
                       token.expires_at_ms, token.rejoin
                FROM cluster_join_tokens AS token LEFT JOIN cluster_nodes AS node ON node.node_uuid = token.bound_node_uuid
                LEFT JOIN cluster_enrollment_public_receipts AS receipt ON receipt.token_id = token.token_id
                WHERE token.authority_sha256 = ? AND token.authority_generation = ?
                  AND token.issued_at_ms <= ?
                  AND token.token_id > ?
                  AND token.token_id NOT IN (SELECT value FROM json_each(?))
                  AND (
                    (token.used_at_ms IS NULL AND token.expires_at_ms > ? AND (
                        (token.rejoin = 0 AND NOT EXISTS (SELECT 1 FROM cluster_nodes WHERE lower(name) = token.node_name))
                        OR (token.rejoin = 1 AND lower(node.name) = token.node_name AND \(Self.admittedWorker)
                            AND node.certificate_generation = token.authority_generation AND node.leaf_expires_at_ms <= ?)
                    ))
                    OR (token.used_at_ms <= ? AND receipt.membership_epoch <= ? AND \(Self.admittedWorker)
                        AND node.certificate_generation = token.authority_generation AND node.leaf_expires_at_ms > ?
                        AND ((token.rejoin = 0 AND token.expires_at_ms > ?)
                             OR (\(Self.unresolvedRejoinReceipt) AND token.expires_at_ms > ?)))
                  )
                ORDER BY token.token_id
                LIMIT 8
                """,
                bindings: [
                    .text(authority.fingerprint), .int64(authority.generation), .int64(nowMilliseconds),
                    .text(cursor?.uuidString.lowercased() ?? ""),
                    .text(String(decoding: excluded, as: UTF8.self)),
                    .int64(nowMilliseconds), .int64(nowMilliseconds), .int64(nowMilliseconds),
                    .int64(authority.membershipEpoch), .int64(nowMilliseconds), .int64(nowMilliseconds),
                    .int64(nowMilliseconds - ClusterEnrollmentInvitation.rejoinReceiptLifetimeMilliseconds)
                ]
            ).map { row in
                guard let tokenID = row[0].flatMap(UUID.init(uuidString:)), let name = row[1], let address = row[2],
                      let worker = row[3].flatMap(UUID.init(uuidString:)), let issued = row[4].flatMap(Int64.init),
                      let expires = row[5].flatMap(Int64.init) else { throw ClusterEnrollmentStateError.invalidReservation }
                return ClusterEnrollmentInvitation(
                    tokenID: tokenID, clusterUUID: authority.cluster, controlNodeUUID: authority.node,
                    workerNodeUUID: worker, nodeName: name, nodeAddress: address, authoritySHA256: authority.fingerprint,
                    authorityGeneration: authority.generation, issuedAtMilliseconds: issued, expiresAtMilliseconds: expires,
                    rejoin: row[6] == "1" ? true : nil
                )
            }
        }
    }

    package func recoverPublicReceipt(
        for invitation: ClusterEnrollmentInvitation, nowMilliseconds: Int64
    ) throws -> (worker: SignedWorker, membershipEpoch: Int64) {
        let current = invitation.isCurrent(at: nowMilliseconds)
        guard current || invitation.allowsRejoinReceipt(at: nowMilliseconds) else {
            throw ClusterEnrollmentStateError.unavailableInvitation
        }
        return try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                let authority = try activeAuthority(on: connection)
                guard invitation.clusterUUID == authority.cluster, invitation.controlNodeUUID == authority.node,
                      invitation.authoritySHA256 == authority.fingerprint, invitation.authorityGeneration == authority.generation else {
                    throw ClusterEnrollmentStateError.unavailableInvitation
                }
                let row = try connection.query(
                    """
                    SELECT receipt.membership_epoch, receipt.authority_der_base64, receipt.server_der_base64, receipt.client_der_base64,
                           node.server_certificate_sha256, node.client_certificate_sha256, node.leaf_expires_at_ms
                    FROM cluster_enrollment_public_receipts AS receipt JOIN cluster_join_tokens AS token USING (token_id)
                    JOIN cluster_nodes AS node ON node.node_uuid = token.bound_node_uuid
                    WHERE token.token_id = ? AND token.bound_node_uuid = ? AND token.node_name = ? AND token.node_address = ?
                      AND token.authority_sha256 = ? AND token.authority_generation = ? AND token.rejoin = ?
                      AND token.issued_at_ms = ? AND token.expires_at_ms = ? AND token.used_at_ms BETWEEN token.issued_at_ms AND ?
                      AND \(Self.admittedWorker)
                      AND node.certificate_generation = token.authority_generation AND node.leaf_expires_at_ms > ?
                      AND (token.rejoin = 0 OR (lower(node.name) = token.node_name AND node.address = token.node_address))
                      AND (? = 1 OR node.last_heartbeat_at_ms IS NULL)
                    """,
                    bindings: [
                        .text(invitation.tokenID.uuidString.lowercased()), .text(invitation.workerNodeUUID.uuidString.lowercased()),
                        .text(invitation.nodeName), .text(invitation.nodeAddress), .text(invitation.authoritySHA256),
                        .int64(invitation.authorityGeneration), .int(invitation.isRejoin ? 1 : 0),
                        .int64(invitation.issuedAtMilliseconds), .int64(invitation.expiresAtMilliseconds),
                        .int64(nowMilliseconds), .int64(nowMilliseconds), .int(current ? 1 : 0)
                    ]
                ).first
                guard let row, let epoch = row[0].flatMap(Int64.init), epoch <= authority.membershipEpoch,
                      let ca = row[1].flatMap({ Data(base64Encoded: $0) }),
                      let server = row[2].flatMap({ Data(base64Encoded: $0) }),
                      let client = row[3].flatMap({ Data(base64Encoded: $0) }),
                      let expiry = row[6].flatMap(Int64.init),
                      Self.digest(ca) == authority.fingerprint, Self.digest(server) == row[4], Self.digest(client) == row[5] else {
                    throw ClusterEnrollmentStateError.unavailableInvitation
                }
                return (try SignedWorker(authorityDER: ca, serverDER: server, clientDER: client, leafExpiresAtMilliseconds: expiry), epoch)
            }
        }
    }

    package func pruneExpired(at nowMilliseconds: Int64, removeSecret: (_ tokenID: UUID) throws -> Void) throws {
        guard nowMilliseconds >= 0 else { throw ClusterEnrollmentStateError.invalidReservation }
        try store.withValidatedConnection { connection in
            try connection.transaction {
                let authority = try activeAuthority(on: connection)
                let rows = try connection.query(
                    """
                    SELECT token.token_id, token.rejoin, receipt.token_id
                    FROM cluster_join_tokens AS token
                    LEFT JOIN cluster_enrollment_public_receipts AS receipt ON receipt.token_id = token.token_id
                    WHERE token.expires_at_ms <= ? AND NOT EXISTS (
                        SELECT 1 FROM cluster_nodes AS node WHERE node.node_uuid = token.bound_node_uuid
                          AND \(Self.unresolvedRejoinReceipt) AND \(Self.admittedWorker)
                          AND token.authority_sha256 = ? AND token.authority_generation = ?
                          AND node.certificate_generation = token.authority_generation
                          AND token.used_at_ms <= ? AND receipt.membership_epoch <= ?
                          AND token.expires_at_ms > ? AND node.leaf_expires_at_ms > ?
                    )
                    ORDER BY token.expires_at_ms, token.token_id LIMIT 64
                    """,
                    bindings: [
                        .int64(nowMilliseconds), .text(authority.fingerprint), .int64(authority.generation),
                        .int64(nowMilliseconds), .int64(authority.membershipEpoch),
                        .int64(nowMilliseconds - ClusterEnrollmentInvitation.rejoinReceiptLifetimeMilliseconds), .int64(nowMilliseconds)
                    ]
                )
                for row in rows {
                    guard let rawID = row[0], let id = UUID(uuidString: rawID) else {
                        throw ClusterEnrollmentStateError.invalidReservation
                    }
                    // A committed rejoin has already removed its exact secret.
                    if row[1] != "1" || row[2] == nil { try removeSecret(id) }
                    try connection.run("DELETE FROM cluster_join_tokens WHERE token_id = ?", bindings: [.text(rawID)])
                }
            }
        }
    }

    private func available(
        tokenID: UUID, nowMilliseconds: Int64, authority: ControlAuthority, on connection: SQLiteConnection
    ) throws -> (invitation: ClusterEnrollmentInvitation, secretSHA256: String) {
        let row = try connection.query(
            """
            SELECT token.token_sha256, token.node_name, token.node_address, token.bound_node_uuid, token.issued_at_ms,
                   token.expires_at_ms, token.rejoin
            FROM cluster_join_tokens AS token LEFT JOIN cluster_nodes AS node ON node.node_uuid = token.bound_node_uuid
            WHERE token.token_id = ? AND token.authority_sha256 = ? AND token.authority_generation = ?
              AND token.used_at_ms IS NULL AND token.issued_at_ms <= ? AND token.expires_at_ms > ?
              AND (
                (token.rejoin = 0 AND NOT EXISTS (SELECT 1 FROM cluster_nodes WHERE lower(name) = token.node_name))
                OR (token.rejoin = 1 AND lower(node.name) = token.node_name AND \(Self.admittedWorker)
                    AND node.certificate_generation = token.authority_generation AND node.leaf_expires_at_ms <= ?)
              )
            """,
            bindings: [
                .text(tokenID.uuidString.lowercased()), .text(authority.fingerprint), .int64(authority.generation),
                .int64(nowMilliseconds), .int64(nowMilliseconds), .int64(nowMilliseconds)
            ]
        ).first
        guard let row, row.count == 7, let digest = row[0], let name = row[1], let address = row[2],
              let worker = row[3].flatMap(UUID.init(uuidString:)),
              let issued = row[4].flatMap(Int64.init), let expires = row[5].flatMap(Int64.init) else {
            throw ClusterEnrollmentStateError.unavailableInvitation
        }
        return (ClusterEnrollmentInvitation(
            tokenID: tokenID, clusterUUID: authority.cluster, controlNodeUUID: authority.node,
            workerNodeUUID: worker, nodeName: name, nodeAddress: address, authoritySHA256: authority.fingerprint,
            authorityGeneration: authority.generation, issuedAtMilliseconds: issued, expiresAtMilliseconds: expires,
            rejoin: row[6] == "1" ? true : nil
        ), digest)
    }

    private func activeAuthority(on connection: SQLiteConnection) throws -> ControlAuthority {
        let row = try connection.query(
            """
            SELECT identity.cluster_uuid, identity.control_node_uuid, identity.ca_certificate_sha256,
                   identity.certificate_generation, identity.membership_epoch
            FROM cluster_identity AS identity
            JOIN cluster_nodes AS node ON node.node_uuid = identity.control_node_uuid
            WHERE identity.singleton = 1 AND identity.recovery_hold = 0 AND node.role = 'control'
              AND node.revoked_at_ms IS NULL AND node.certificate_generation = identity.certificate_generation
            """
        ).first
        guard let row, row.count == 5,
              let cluster = row[0].flatMap(UUID.init(uuidString:)), let node = row[1].flatMap(UUID.init(uuidString:)),
              let fingerprint = row[2], let generation = row[3].flatMap(Int64.init),
              let epoch = row[4].flatMap(Int64.init) else { throw ClusterEnrollmentStateError.controlUnavailable }
        return ControlAuthority(cluster: cluster, node: node, fingerprint: fingerprint, generation: generation, membershipEpoch: epoch)
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func isValidAddress(_ address: String) -> Bool {
        (1...512).contains(address.utf8.count) && address.utf8.allSatisfy { (33...126).contains($0) }
    }

    private struct ControlAuthority {
        let cluster: UUID
        let node: UUID
        let fingerprint: String
        let generation: Int64
        let membershipEpoch: Int64
    }
}
