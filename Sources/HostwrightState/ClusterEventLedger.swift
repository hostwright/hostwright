import Foundation
import HostwrightObservability

extension EventLedger {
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
        timestamp: Date = Date()
    ) throws -> EventRecord {
        let validLinkMeasurement = link.map { sample in
            kind == .linkHeartbeat || (kind == .linkDisconnected && sample.bytesTransferred != nil &&
                sample.roundTripMilliseconds == nil && sample.openStreams == nil && sample.heartbeatAgeMilliseconds == nil)
        } ?? true
        guard validLinkMeasurement,
              assignmentLatencyMilliseconds == nil || kind == .assignmentCompleted,
              nodeCondition == nil || kind == .nodeConditionChanged,
              assignmentRefusal == nil || kind == .assignmentRefused else {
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
            assignmentRefusal: assignmentRefusal
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return EventRecord(
            id: UUID().uuidString.lowercased(),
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

    static func decode(_ event: EventRecord) -> Self? {
        guard event.source == source, ClusterEventKind(rawValue: event.type) != nil else { return nil }
        return decode(event.payloadJSONRedacted)
    }

    static func decode(_ json: String) -> Self? {
        guard json.utf8.count <= 2_048 else { return nil }
        return try? JSONDecoder().decode(Self.self, from: Data(json.utf8))
    }
}
