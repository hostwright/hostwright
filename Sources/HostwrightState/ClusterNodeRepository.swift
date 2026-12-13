import Foundation
import HostwrightControlPlane
import HostwrightCore
import HostwrightScheduler

package struct ClusterNodeCapacityReport: Codable, Equatable, Sendable {
    package static let maximumEncodedBytes = 65_536

    package let capacity: SchedulerNodeCapacitySnapshot
    package let pressure: SchedulerHostPressureRecord
    package let productVersion: String?

    package init(capacity: SchedulerNodeCapacitySnapshot, pressure: SchedulerHostPressureRecord, productVersion: String? = nil) throws {
        guard capacity.nodeID == pressure.nodeID, capacity.capacity.resourceNames == ["cpu", "memory"] else {
            throw ClusterNodeReportError.invalidReport
        }
        self.capacity = capacity
        self.pressure = pressure
        if let productVersion {
            _ = try ClusterNodeSessionMode(localRelease: HostwrightIdentity.version, peerRelease: productVersion)
        }
        self.productVersion = productVersion
    }

    package func sessionMode(localRelease: String = HostwrightIdentity.version) throws -> ClusterNodeSessionMode {
        guard let productVersion else { return .observationOnly }
        return try ClusterNodeSessionMode(localRelease: localRelease, peerRelease: productVersion)
    }

    package init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            capacity: fields.decode(SchedulerNodeCapacitySnapshot.self, forKey: .capacity),
            pressure: fields.decode(SchedulerHostPressureRecord.self, forKey: .pressure),
            productVersion: fields.decodeIfPresent(String.self, forKey: .productVersion)
        )
    }
}

package struct ClusterNodeStatusRecord: Encodable, Sendable {
    package enum Role: String, Encodable, Sendable { case control, worker }
    package enum CapacityStatus: String, Encodable, Sendable { case current, stale, unavailable }

    package let nodeUUID: UUID
    package let name: String
    package let role: Role
    package let condition: String
    package let cordoned: Bool
    package let productVersion: String?
    package let requiresReauthorization: Bool
    package let revokedAtMilliseconds: Int64?
    package let lastHeartbeatAtMilliseconds: Int64?
    package let capacityReceivedAtMilliseconds: Int64?
    package let capacityStatus: CapacityStatus
    package let capacity: ClusterNodeCapacityReport?
    package let labels: [String: String]?
    package let taints: [NodeTaint]?

    package func placementMetadataDigest() throws -> String? {
        guard let labels, let taints else { return nil }
        return try SchedulerAdmissionCanonicalJSON.digest(ClusterNodeMetadata(labels: labels, taints: taints))
    }
}

enum ClusterNodeReportError: Error, Equatable, StateTransactionPreservedError {
    case invalidReport, staleReport, unauthorizedNode
}

package struct ClusterNodeRepository: Sendable {
    package struct PlacementPin: Codable, Equatable, Sendable {
        private let name: String
        private let metadataDigest: String
        private let generation: Int64
        private let capacityDigest: String
        private let posture: SchedulerHostPosture

        package init(name: String, metadataDigest: String, report: ClusterNodeCapacityReport) {
            self.name = name
            self.metadataDigest = metadataDigest
            generation = report.capacity.generation
            capacityDigest = report.capacity.capacityDigest
            posture = report.pressure.posture
        }

        package func permitsDrainReplay(with current: Self) -> Bool {
            current.generation >= generation && current.capacityDigest == capacityDigest && current.posture == posture
                && current.metadataDigest == metadataDigest && current.name == name
        }
    }

    package struct ControlIdentity: Equatable, Sendable {
        package let nodeUUID: UUID
        package let certificateGeneration: Int64
    }

    package struct AuthenticatedWorker: Sendable {
        let clusterUUID: UUID
        let nodeUUID: UUID
        let certificateGeneration: Int64
        let authoritySHA256: String
        let presentedLeaf: ClusterWorkerRemovalRepository.PresentedLeaf

        package init(
            clusterUUID: UUID, nodeUUID: UUID, certificateGeneration: Int64, authoritySHA256: String,
            presentedLeaf: ClusterWorkerRemovalRepository.PresentedLeaf
        ) {
            self.clusterUUID = clusterUUID
            self.nodeUUID = nodeUUID
            self.certificateGeneration = certificateGeneration
            self.authoritySHA256 = authoritySHA256
            self.presentedLeaf = presentedLeaf
        }
    }

    package struct Page: Sendable {
        package let nodes: [ClusterNodeStatusRecord]
        package let nextName: String?
    }

    package static let pageSize = 64
    private static let maximumAgeMilliseconds: Int64 = 30_000
    private let store: SQLiteStateStore
    package var secretPolicy: ClusterSecretPolicyRepository { ClusterSecretPolicyRepository(store: store) }
    package var metadata: ClusterNodeMetadataRepository { ClusterNodeMetadataRepository(store: store) }

    private static let rosterProjection = ClusterHeartbeatRepository.conditionQuery + "\n" + """
        SELECT node_uuid, name, role, current_condition, cordoned, last_heartbeat_at_ms,
               capacity_received_at_ms, capacity_sha256, capacity_report_json, recovery_hold,
               revoked_at_ms, requires_reauthorization, leaf_expires_at_ms, current_generation
        """
    private static let roster = rosterProjection + "\nFROM roster"
    private static let rosterWithMetadata = rosterProjection + ", labels_json, taints_json FROM roster"

    package init(store: SQLiteStateStore) {
        self.store = store
    }

    package func list(after name: String?, now: Date = Date(), includeMetadata: Bool = false) throws -> Page {
        guard let current = Self.milliseconds(now) else { throw ClusterHeartbeatError.invalidClock }
        return try store.withValidatedConnection(readOnly: true) { connection in
            let rows = try connection.query(
                (includeMetadata ? Self.rosterWithMetadata : Self.roster) + " WHERE (? IS NULL OR name > ?) ORDER BY name LIMIT ?",
                bindings: ClusterHeartbeatRepository.conditionBindings(now: current) + [optionalText(name), optionalText(name), .int(Self.pageSize + 1)]
            )
            let nodes = try rows.prefix(Self.pageSize).map { try Self.status($0, now: current) }
            return Page(nodes: nodes, nextName: rows.count > Self.pageSize ? nodes.last?.name : nil)
        }
    }

    package func load(nameOrUUID identifier: String, now: Date = Date()) throws -> ClusterNodeStatusRecord? {
        guard let current = Self.milliseconds(now) else { throw ClusterHeartbeatError.invalidClock }
        let id = UUID(uuidString: identifier)?.uuidString.lowercased()
        return try store.withValidatedConnection(readOnly: true) { connection in
            try connection.query(
                Self.rosterWithMetadata + " WHERE node_uuid = ? OR name = ? ORDER BY node_uuid = ? DESC LIMIT 1",
                bindings: ClusterHeartbeatRepository.conditionBindings(now: current) + [optionalText(id), .text(identifier), optionalText(id)]
            ).first.map { try Self.status($0, now: current) }
        }
    }

    static func requirePlacementPins(
        _ pins: [UUID: PlacementPin], controlNode: UUID? = nil, on connection: SQLiteConnection
    ) throws {
        guard let now = milliseconds(Date()) else { throw ClusterHeartbeatError.invalidClock }
        for (node, pin) in pins {
            let role: ClusterNodeStatusRecord.Role = node == controlNode ? .control : .worker
            _ = try requirePlacementCapacity(node: node, pin: pin, role: role, now: now, on: connection)
        }
    }

    static func requirePlacementCapacity(
        node: UUID, pin: PlacementPin, role: ClusterNodeStatusRecord.Role = .worker, now: Int64, on connection: SQLiteConnection
    ) throws -> ResourceVector {
        let row = try connection.query(
            rosterWithMetadata + " WHERE node_uuid = ?",
            bindings: ClusterHeartbeatRepository.conditionBindings(now: now) + [.text(node.uuidString.lowercased())]
        ).first
        guard let row else { throw SchedulerAdmissionError.staleInput(field: "cluster-placement") }
        let entry = try status(row, now: now)
        guard let report = entry.capacity, try eligiblePlacementPin(entry, role: role) == pin else {
            throw SchedulerAdmissionError.staleInput(field: "cluster-placement")
        }
        return report.capacity.capacity
    }

    static func requireRolloutTarget(
        _ node: UUID, role: ClusterNodeStatusRecord.Role = .worker, now: Int64, on connection: SQLiteConnection
    ) throws {
        let row = try connection.query(
            rosterWithMetadata + " WHERE node_uuid = ?",
            bindings: ClusterHeartbeatRepository.conditionBindings(now: now) + [.text(node.uuidString.lowercased())]
        ).first
        guard let row, try eligiblePlacementPin(status(row, now: now), role: role) != nil else {
            throw ClusterDisruptionPermitError.invalidObservation
        }
    }

    private static func eligiblePlacementPin(
        _ entry: ClusterNodeStatusRecord, role: ClusterNodeStatusRecord.Role = .worker
    ) throws -> PlacementPin? {
        guard entry.role == role, entry.condition == "Ready", !entry.cordoned, entry.capacityStatus == .current,
              let report = entry.capacity, let metadata = try entry.placementMetadataDigest() else { return nil }
        return PlacementPin(name: entry.name, metadataDigest: metadata, report: report)
    }

    package func localControlIdentity() throws -> ControlIdentity? {
        try store.withValidatedConnection(readOnly: true, Self.localControlIdentity)
    }

    package func requireStandaloneScheduling() throws {
        try store.withValidatedConnection(readOnly: true) { connection in
            guard try connection.query("SELECT 1 FROM cluster_identity UNION ALL SELECT 1 FROM cluster_membership").isEmpty else {
                throw SchedulerAdmissionError.staleInput(field: "cluster-control-identity")
            }
        }
    }

    static let localControlIdentityQuery = """
        SELECT n.node_uuid, n.certificate_generation
        FROM cluster_identity c JOIN cluster_nodes n ON n.node_uuid = c.control_node_uuid
        WHERE c.singleton = 1 AND c.recovery_hold = 0 AND c.certificate_generation = n.certificate_generation
          AND n.role = 'control' AND n.revoked_at_ms IS NULL
        """

    static func localControlIdentity(_ connection: SQLiteConnection) throws -> ControlIdentity? {
        let row = try connection.query(localControlIdentityQuery).first
        guard let row else { return nil }
        guard let id = row[0].flatMap(UUID.init(uuidString:)), let generation = row[1].flatMap(Int64.init) else {
            throw ClusterNodeReportError.invalidReport
        }
        return ControlIdentity(nodeUUID: id, certificateGeneration: generation)
    }

    package func recordLocalControlReport(
        _ report: ClusterNodeCapacityReport, identity: ControlIdentity, now: Date
    ) throws {
        guard let receivedAt = Self.milliseconds(now), report.capacity.nodeID == identity.nodeUUID,
              Self.isCurrent(report, receivedAt: receivedAt, now: receivedAt) else {
            throw ClusterNodeReportError.staleReport
        }
        let json = try ControlPlaneCanonicalJSON.encode(report)
        guard json.count <= ClusterNodeCapacityReport.maximumEncodedBytes else { throw ClusterNodeReportError.invalidReport }
        try store.withValidatedConnection { connection in
            try connection.transaction {
                guard try Self.localControlIdentity(connection) == identity else {
                    throw ClusterNodeReportError.unauthorizedNode
                }
                let nodeID = identity.nodeUUID.uuidString.lowercased()
                guard let row = try connection.query("""
                    SELECT capacity_sha256, capacity_report_json, capacity_received_at_ms, condition
                    FROM cluster_nodes WHERE node_uuid = ?
                    """, bindings: [.text(nodeID)]).first, let previousCondition = row[3] else {
                    throw ClusterNodeReportError.invalidReport
                }
                if let prior = try Self.report(for: identity.nodeUUID, digest: row[0], json: row[1]) {
                    if prior == report { return }
                    guard let previousReceipt = row[2].flatMap(Int64.init), receivedAt >= previousReceipt,
                          report.pressure.generation > prior.pressure.generation,
                          report.capacity.generation > prior.capacity.generation || report.capacity == prior.capacity else {
                        throw ClusterNodeReportError.staleReport
                    }
                }
                try connection.run("""
                    UPDATE cluster_nodes
                    SET capacity_sha256 = ?, capacity_report_json = ?, capacity_received_at_ms = ?
                    WHERE node_uuid = ?
                    """, bindings: [
                        .text(report.capacity.capacityDigest), .text(String(decoding: json, as: UTF8.self)),
                        .int64(receivedAt), .text(nodeID)
                    ])
                try ClusterHeartbeatRepository.transition(
                    nodeID: nodeID, from: previousCondition, to: .ready, now: now, on: connection
                )
            }
        }
    }

    package func recordWorkerReport(
        _ report: ClusterNodeCapacityReport, authenticatedWorker worker: AuthenticatedWorker,
        authority: ClusterWorkerRemovalAuthority, clusterOperationUUID: UUID = UUID(), now: Date = Date()
    ) throws {
        guard worker.nodeUUID == report.capacity.nodeID, worker.clusterUUID == authority.clusterUUID,
              worker.certificateGeneration == authority.authorityGeneration, worker.authoritySHA256 == authority.authoritySHA256 else {
            throw ClusterNodeReportError.unauthorizedNode
        }
        guard let receivedAt = Self.milliseconds(now), let observedAt = Self.timestamp(report.pressure.observedAt),
              Self.isCurrent(report, receivedAt: receivedAt, now: receivedAt, remote: true) else {
            throw ClusterNodeReportError.staleReport
        }
        let json = try ControlPlaneCanonicalJSON.encode(report)
        guard json.count <= ClusterNodeCapacityReport.maximumEncodedBytes else { throw ClusterNodeReportError.invalidReport }
        let nodeID = worker.nodeUUID.uuidString.lowercased()
        let condition: ClusterHeartbeatRepository.Condition = try report.sessionMode() == .operational ? .ready : .versionSkew
        try store.withValidatedConnection { connection in
            try connection.transaction {
                try ClusterWorkerRemovalRepository.requireActiveWorker(
                    worker.nodeUUID, authority: authority, presentedLeaf: worker.presentedLeaf,
                    nowMilliseconds: receivedAt, on: connection
                )
                guard let row = try connection.query("""
                    SELECT capacity_sha256, capacity_report_json, capacity_received_at_ms, last_heartbeat_at_ms, condition
                    FROM cluster_nodes WHERE node_uuid = ?
                    """, bindings: [.text(nodeID)]).first, let previousCondition = row[4] else {
                    throw ClusterNodeReportError.invalidReport
                }
                guard receivedAt >= max(row[2].flatMap(Int64.init) ?? 0, row[3].flatMap(Int64.init) ?? 0) else {
                    throw ClusterNodeReportError.staleReport
                }
                if let prior = try Self.report(for: worker.nodeUUID, digest: row[0], json: row[1]) {
                    if prior == report {
                        if condition == .versionSkew {
                            try ClusterHeartbeatRepository.transition(
                                nodeID: nodeID, from: previousCondition, to: condition, now: now,
                                clusterOperationUUID: clusterOperationUUID, on: connection
                            )
                        }
                        return
                    }
                    guard let priorObservedAt = Self.timestamp(prior.pressure.observedAt), observedAt >= priorObservedAt,
                          report.pressure.generation > prior.pressure.generation,
                          report.capacity.generation > prior.capacity.generation || report.capacity == prior.capacity else {
                        throw ClusterNodeReportError.staleReport
                    }
                }
                try connection.run("""
                    UPDATE cluster_nodes SET capacity_sha256 = ?, capacity_report_json = ?, capacity_received_at_ms = ?,
                        last_heartbeat_at_ms = ?
                    WHERE node_uuid = ?
                    """, bindings: [
                        .text(report.capacity.capacityDigest), .text(String(decoding: json, as: UTF8.self)),
                        .int64(receivedAt), .int64(receivedAt), .text(nodeID)
                    ])
                try ClusterHeartbeatRepository.transition(
                    nodeID: nodeID, from: previousCondition, to: condition, now: now,
                    clusterOperationUUID: clusterOperationUUID, on: connection
                )
            }
        }
    }

    private static func status(_ row: [String?], now current: Int64) throws -> ClusterNodeStatusRecord {
        guard [14, 16].contains(row.count), let id = row[0].flatMap(UUID.init(uuidString:)), let name = row[1],
              let role = row[2].flatMap(ClusterNodeStatusRecord.Role.init), let condition = row[3] else {
            throw ClusterNodeReportError.invalidReport
        }
        let revokedAt = row[10].flatMap(Int64.init)
        guard row[11] == "0" || row[11] == "1", row[10] == nil || revokedAt != nil else {
            throw ClusterNodeReportError.invalidReport
        }
        let capacity = try report(for: id, digest: row[7], json: row[8])
        let receivedAt = row[6].flatMap(Int64.init)
        let capacityStatus: ClusterNodeStatusRecord.CapacityStatus
        if let capacity, let receivedAt {
            let validIdentity = row[9] == "0" && row[10] == nil && row[11] == "0" && row[13] == "1"
                && (role == .control || row[12].flatMap(Int64.init).map { $0 > current } == true)
            capacityStatus = validIdentity && isCurrent(capacity, receivedAt: receivedAt, now: current, remote: role == .worker)
                ? .current : .stale
        } else {
            guard capacity == nil, receivedAt == nil else { throw ClusterNodeReportError.invalidReport }
            capacityStatus = .unavailable
        }
        let metadata: ClusterNodeMetadata?
        if row.count == 16, let labels = row[14], let taints = row[15] {
            metadata = try ClusterNodeMetadata(labelsJSON: labels, taintsJSON: taints)
        } else {
            metadata = nil
        }
        return ClusterNodeStatusRecord(
            nodeUUID: id, name: name, role: role, condition: condition, cordoned: row[4] == "1",
            productVersion: role == .control ? HostwrightIdentity.version : capacity?.productVersion,
            requiresReauthorization: row[11] == "1", revokedAtMilliseconds: revokedAt,
            lastHeartbeatAtMilliseconds: row[5].flatMap(Int64.init), capacityReceivedAtMilliseconds: receivedAt,
            capacityStatus: capacityStatus, capacity: capacity, labels: metadata?.labels, taints: metadata?.taints
        )
    }

    private static func report(for nodeUUID: UUID, digest: String?, json: String?) throws -> ClusterNodeCapacityReport? {
        guard let json else { return nil }
        guard json.utf8.count <= ClusterNodeCapacityReport.maximumEncodedBytes, let report = try? JSONDecoder().decode(
            ClusterNodeCapacityReport.self, from: Data(json.utf8)
        ), report.capacity.nodeID == nodeUUID, report.capacity.capacityDigest == digest else {
            throw ClusterNodeReportError.invalidReport
        }
        return report
    }

    private static func isCurrent(
        _ report: ClusterNodeCapacityReport, receivedAt: Int64, now: Int64, remote: Bool = false
    ) -> Bool {
        guard let observedAt = timestamp(report.pressure.observedAt) else { return false }
        return receivedAt <= now && now - receivedAt < maximumAgeMilliseconds
            && (remote || observedAt <= now) && abs(now - observedAt) < maximumAgeMilliseconds
    }

    private static func timestamp(_ value: String) -> Int64? {
        let observation = try? SchedulerAdmissionValidation.timestamp(value, field: "cluster-pressure-observed-at")
        return observation.flatMap(milliseconds)
    }

    static func milliseconds(_ date: Date) -> Int64? {
        guard let value = Int64(exactly: (date.timeIntervalSince1970 * 1_000).rounded(.down)), value >= 0 else { return nil }
        return value
    }
}
