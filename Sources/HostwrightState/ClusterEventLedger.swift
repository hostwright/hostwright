import Foundation
import HostwrightCore
import HostwrightObservability

extension EventLedger {
    static func insertServiceStreamDenial(
        operation: ClusterOperationContext, node: UUID, on connection: SQLiteConnection
    ) throws {
        let event = try clusterRecord(.serviceStreamDenied, operation: operation, nodeUUID: node, severity: .warning)
        try insert(event.redacted(), on: connection)
    }

    static let clusterLinkObservationStart = "daemon.cluster.link-observation-started"
    static let clusterLinkObservationSource = "hostwrightd"

    package func recordClusterLinkObservationStart(timestamp: Date = Date()) throws {
        try append([EventRecord(
            id: UUID().uuidString.lowercased(), timestamp: ISO8601DateFormatter().string(from: timestamp),
            severity: .info, type: Self.clusterLinkObservationStart, source: Self.clusterLinkObservationSource,
            projectID: nil, serviceName: nil, runtimeAdapter: nil,
            message: "Cluster link observation started.", payloadJSONRedacted: "{}"
        )])
    }

    package func recordClusterImagePrepared(operation: UUID, worker: UUID, recordedBy node: UUID) throws {
        let key = [operation, worker, node].map { $0.uuidString.lowercased() }.joined(separator: "/")
        let id = HostwrightResourceUUID.legacy(kind: "cluster-image-prepared", identifier: key)
        let event = try Self.clusterRecord(
            .imagePrepared, operation: .init(clusterOperationUUID: operation), nodeUUID: worker, eventID: id
        ).redacted()
        try recordUniqueClusterEvent(event)
    }

    package func recordClusterPlanningRefusal(operation: UUID, worker: UUID, reason: ClusterAssignmentRefusalReason) throws {
        let key = [operation.uuidString.lowercased(), worker.uuidString.lowercased(), reason.rawValue].joined(separator: "/")
        let id = HostwrightResourceUUID.legacy(kind: "cluster-assignment-refused", identifier: key)
        let event = try Self.clusterRecord(
            .assignmentRefused, operation: .init(clusterOperationUUID: operation), nodeUUID: worker,
            severity: .warning, assignmentRefusal: reason, eventID: id
        ).redacted()
        try recordUniqueClusterEvent(event)
    }

    package func recordClusterSecretDelivered(operation: UUID, binding: ClusterSecretBindingScope) throws {
        let key = [operation, binding.nodeUUID, binding.bindingUUID].map { $0.uuidString.lowercased() }.joined(separator: "/")
        let event = try Self.clusterRecord(
            .secretDelivered, operation: .init(clusterOperationUUID: operation), nodeUUID: binding.nodeUUID,
            name: binding.name, eventID: HostwrightResourceUUID.legacy(kind: "cluster-secret-delivery-control", identifier: key)
        ).redacted()
        try recordUniqueClusterEvent(event)
    }

    private func recordUniqueClusterEvent(_ event: EventRecord) throws {
        try store.withValidatedConnection { connection in
            try connection.transaction {
                try Self.insertUniqueClusterEvent(event, on: connection)
            }
        }
    }

    private static func insertUniqueClusterEvent(_ event: EventRecord, on connection: SQLiteConnection) throws {
        let existing = try connection.query("""
            SELECT type, source, payload_json_redacted FROM event_ledger WHERE id = ?
            """, bindings: [.text(event.id)])
        if existing.isEmpty {
            try insert(event, on: connection)
        } else if existing != [[event.type, event.source, event.payloadJSONRedacted]] {
            throw StateStoreError.invalidRecord("The saved cluster event has conflicting scope.")
        }
    }

    static func insertRestoreInventoryTrace(
        _ request: ClusterRestoreInventoryRequest, recordedBy node: UUID, timestamp: Date, on connection: SQLiteConnection
    ) throws {
        let key = [request.recoveryUUID, request.workerNodeUUID, node].map { $0.uuidString.lowercased() }.joined(separator: "/")
        let id = HostwrightResourceUUID.legacy(kind: "cluster-link-restore-inventory", identifier: key)
        let event = try clusterRecord(
            .linkRestoreInventory, operation: .init(clusterOperationUUID: request.recoveryUUID),
            nodeUUID: request.workerNodeUUID, timestamp: timestamp, eventID: id
        )
        try insertUniqueClusterEvent(event.redacted(), on: connection)
    }

    static func insertWorkerAssignmentCompletion(
        groupID: String, node: UUID, updatedAt: String, on connection: SQLiteConnection
    ) throws {
        let rows = try connection.query("""
            SELECT inputs.cluster_operation_uuid
            FROM operation_groups AS saga
            JOIN projects AS project ON project.id = saga.project_id
            JOIN cluster_accepted_assignments AS accepted
                ON accepted.project_uuid = project.resource_uuid AND accepted.fencing_token = saga.fencing_token
                AND accepted.node_plan_sha256 = saga.plan_hash
            JOIN cluster_assignment_recovery_inputs AS inputs
                ON inputs.assignment_uuid = accepted.assignment_uuid AND inputs.cluster_uuid = accepted.cluster_uuid
                AND inputs.cluster_operation_uuid = saga.operation_id
            JOIN cluster_membership AS membership
                ON membership.cluster_uuid = inputs.cluster_uuid AND membership.node_uuid = inputs.node_uuid
                AND membership.control_node_uuid = inputs.control_node_uuid
                AND membership.ca_certificate_sha256 = inputs.authority_sha256
            WHERE saga.id = ? AND saga.status = 'succeeded' AND saga.group_kind = 'lifecycle-v1'
                AND saga.checkpoint = 'verified'
                AND membership.singleton = 1 AND inputs.node_uuid = ? AND inputs.accepted_release = ?
                AND (
                    (saga.planned_action_type IN ('up', 'start', 'down', 'stop') AND inputs.superseded_stop_plan_json IS NULL)
                    OR (saga.planned_action_type = 'stop'
                        AND json_extract(inputs.superseded_stop_plan_json, '$.groupID') = saga.id)
                )
                AND NOT EXISTS (SELECT 1 FROM cluster_worker_reset WHERE completed = 0)
                AND NOT EXISTS (
                    SELECT 1 FROM cluster_accepted_assignments AS newer
                    WHERE newer.cluster_uuid = accepted.cluster_uuid AND newer.project_uuid = accepted.project_uuid
                    AND newer.generation > accepted.generation
                )
            """, bindings: [.text(groupID), .text(node.uuidString.lowercased()), .text(HostwrightIdentity.version)])
        guard !rows.isEmpty else { return }
        guard rows.count == 1, let raw = rows[0][0], let operation = UUID(uuidString: raw),
              let timestamp = ISO8601DateFormatter().date(from: updatedAt) else {
            throw StateStoreError.invalidRecord("Cannot correlate the worker assignment completion.")
        }
        try insertAssignmentCompletion(operation: operation, node: node, timestamp: timestamp, on: connection)
    }

    static func insertAssignmentCompletion(
        operation: UUID, node: UUID, timestamp: Date, latencyMilliseconds: UInt64? = nil, on connection: SQLiteConnection
    ) throws {
        let event = try clusterRecord(
            .assignmentCompleted, operation: .init(clusterOperationUUID: operation), nodeUUID: node,
            assignmentLatencyMilliseconds: latencyMilliseconds, timestamp: timestamp
        )
        try insert(event.redacted(), on: connection)
    }

    public func appendClusterEvent(
        _ kind: ClusterEventKind,
        operation: ClusterOperationContext,
        nodeUUID: UUID,
        projectID: String? = nil,
        severity: StateEventSeverity = .info,
        link: ClusterLinkMeasurement? = nil,
        assignmentLatencyMilliseconds: UInt64? = nil,
        name: String? = nil,
        nodeCondition: ClusterNodeCondition? = nil,
        assignmentRefusal: ClusterAssignmentRefusalReason? = nil,
        timestamp: Date = Date()
    ) throws {
        try append([Self.clusterRecord(
            kind, operation: operation, nodeUUID: nodeUUID, projectID: projectID, severity: severity,
            link: link, assignmentLatencyMilliseconds: assignmentLatencyMilliseconds, name: name, nodeCondition: nodeCondition,
            assignmentRefusal: assignmentRefusal,
            timestamp: timestamp
        )])
    }

    static func insertReplicaReplacement(_ permit: ClusterDisruptionPermit, timestamp: Date, on connection: SQLiteConnection) throws {
        let event = try clusterRecord(.assignmentReplicaReplaced, operation: .init(clusterOperationUUID: permit.operationUUID),
            nodeUUID: permit.target.nodeUUID, timestamp: timestamp, rolloutPermitUUID: permit.id)
        try insert(event.redacted(), on: connection)
    }

    static func insertWorkerEnrollment(
        _ invitation: ClusterEnrollmentInvitation, epoch: Int64, timestamp: Date, on connection: SQLiteConnection
    ) throws {
        let operation = try invitation.membershipOperationUUID(epoch: epoch)
        let event = try clusterRecord(invitation.isRejoin ? .nodeRejoined : .nodeJoined,
            operation: .init(clusterOperationUUID: operation), nodeUUID: invitation.workerNodeUUID, timestamp: timestamp)
        try insert(event.redacted(), on: connection)
    }

    static func clusterRecord(
        _ kind: ClusterEventKind,
        operation: ClusterOperationContext,
        nodeUUID: UUID,
        projectID: String? = nil,
        severity: StateEventSeverity = .info,
        link: ClusterLinkMeasurement? = nil,
        assignmentLatencyMilliseconds: UInt64? = nil,
        name: String? = nil,
        nodeCondition: ClusterNodeCondition? = nil,
        assignmentRefusal: ClusterAssignmentRefusalReason? = nil,
        timestamp: Date = Date(),
        eventID: String = UUID().uuidString.lowercased(),
        rolloutPermitUUID: UUID? = nil
    ) throws -> EventRecord {
        let validLinkMeasurement = link.map { sample in
            kind == .linkHeartbeat || (kind == .linkDisconnected && sample.bytesTransferred != nil &&
                sample.roundTripMilliseconds == nil && sample.openStreams == nil && sample.heartbeatAgeMilliseconds == nil)
        } ?? true
        guard validLinkMeasurement,
              assignmentLatencyMilliseconds == nil || kind == .assignmentCompleted,
              nodeCondition == nil || kind == .nodeConditionChanged,
              assignmentRefusal == nil || kind == .assignmentRefused,
              (rolloutPermitUUID != nil) == (kind == .assignmentReplicaReplaced) else {
            throw StateStoreError.invalidRecord("Cluster metric measurements do not match the event.")
        }
        let isSecretEvent = kind == .secretDelivered || kind == .secretRevoked
        let validName = name.map { $0.wholeMatch(of: /[A-Za-z_][A-Za-z0-9_.-]{0,127}/) != nil }
        guard isSecretEvent == (name != nil), validName != false else {
            throw StateStoreError.invalidRecord("Cluster secret events require a plain secret name.")
        }

        let payload = ClusterEventPayload(
            clusterOperationUUID: operation.clusterOperationUUID,
            nodeUUID: nodeUUID,
            link: link,
            assignmentLatencyMilliseconds: assignmentLatencyMilliseconds,
            name: name,
            nodeCondition: nodeCondition,
            assignmentRefusal: assignmentRefusal,
            rolloutPermitUUID: rolloutPermitUUID
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return EventRecord(
            id: eventID,
            timestamp: ISO8601DateFormatter().string(from: timestamp),
            severity: severity,
            type: kind.rawValue,
            source: ClusterEventPayload.source,
            projectID: projectID,
            serviceName: nil,
            runtimeAdapter: nil,
            message: kind.rawValue,
            payloadJSONRedacted: String(decoding: try encoder.encode(payload), as: UTF8.self)
        )
    }
}

struct ClusterEventPayload: Codable {
    static let source = "cluster"

    let clusterOperationUUID: UUID
    let nodeUUID: UUID
    let link: ClusterLinkMeasurement?
    let assignmentLatencyMilliseconds: UInt64?
    let name: String?
    let nodeCondition: ClusterNodeCondition?
    let assignmentRefusal: ClusterAssignmentRefusalReason?
    let rolloutPermitUUID: UUID?

    static func decode(_ event: EventRecord) -> Self? {
        guard event.source == source, ClusterEventKind(rawValue: event.type) != nil else { return nil }
        return decode(event.payloadJSONRedacted)
    }

    static func decode(_ json: String) -> Self? {
        guard json.utf8.count <= 2_048 else { return nil }
        return try? JSONDecoder().decode(Self.self, from: Data(json.utf8))
    }
}
