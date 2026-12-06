import Foundation
import HostwrightObservability

func clusterMetricSeries(
    _ connection: SQLiteConnection,
    dropped: inout [String: UInt64]
) throws -> [HostwrightMetricSeries] {
    var roundTrip = ClusterDurationSummary()
    var heartbeatAge = ClusterDurationSummary()
    var assignmentLatency = ClusterDurationSummary()
    var bytesTransferred: UInt64?
    var openStreamsByNode: [UUID: (linkID: UUID, count: UInt32)] = [:]
    var measuredOpenStreams = false

    try connection.forEachRow(
        """
        SELECT type, substr(payload_json_redacted, 1, 2049)
        FROM event_ledger
        WHERE (source = ? AND type IN (?, ?, ?, ?)) OR (source = ? AND type = ?)
        ORDER BY rowid
        """,
        bindings: [
            .text(ClusterEventPayload.source),
            .text(ClusterEventKind.linkConnected.rawValue),
            .text(ClusterEventKind.linkHeartbeat.rawValue),
            .text(ClusterEventKind.linkDisconnected.rawValue),
            .text(ClusterEventKind.assignmentCompleted.rawValue),
            .text(EventLedger.clusterLinkObservationSource),
            .text(EventLedger.clusterLinkObservationStart)
        ]
    ) { row in
        if row[0] == EventLedger.clusterLinkObservationStart {
            openStreamsByNode.removeAll(keepingCapacity: true)
            return
        }
        guard let type = row[0], let kind = ClusterEventKind(rawValue: type),
              let json = row[1], let payload = ClusterEventPayload.decode(json) else {
            dropped["invalid-record", default: 0] += 1
            return
        }
        if kind == .linkHeartbeat || kind == .linkDisconnected {
            if let bytes = payload.link?.bytesTransferred {
                let next = (bytesTransferred ?? 0).addingReportingOverflow(bytes)
                bytesTransferred = next.overflow ? UInt64.max : next.partialValue
                if next.overflow { dropped["overflow", default: 0] += 1 }
            }
        }
        switch kind {
        case .linkConnected:
            if let previous = openStreamsByNode[payload.nodeUUID], previous.linkID != payload.clusterOperationUUID {
                openStreamsByNode.removeValue(forKey: payload.nodeUUID)
            }
        case .linkHeartbeat:
            guard let sample = payload.link else { return }
            roundTrip.record(sample.roundTripMilliseconds)
            heartbeatAge.record(sample.heartbeatAgeMilliseconds)
            if let value = sample.openStreams {
                measuredOpenStreams = true
                openStreamsByNode[payload.nodeUUID] = (payload.clusterOperationUUID, value)
            }
        case .linkDisconnected:
            if openStreamsByNode[payload.nodeUUID]?.linkID == payload.clusterOperationUUID {
                openStreamsByNode.removeValue(forKey: payload.nodeUUID)
            }
        case .assignmentCompleted:
            assignmentLatency.record(payload.assignmentLatencyMilliseconds)
        default:
            break
        }
    }

    var series = [
        roundTrip.series(named: ClusterMetric.roundTrip),
        heartbeatAge.series(named: ClusterMetric.heartbeatAge),
        assignmentLatency.series(named: ClusterMetric.assignmentLatency)
    ].compactMap { $0 }
    if let bytesTransferred {
        series.append(HostwrightMetricSeries(
            name: ClusterMetric.transferredBytes, type: .counter, value: bytesTransferred
        ))
    }
    if measuredOpenStreams {
        let openStreams = openStreamsByNode.values.reduce(UInt64(0)) { $0 + UInt64($1.count) }
        series.append(HostwrightMetricSeries(name: ClusterMetric.openStreams, type: .gauge, value: openStreams))
    }
    return series
}

private struct ClusterDurationSummary {
    private var count: UInt64 = 0
    private var sum: Double = 0
    private var minimum: Double?
    private var maximum: Double?

    mutating func record(_ milliseconds: UInt64?) {
        guard let milliseconds else { return }
        let seconds = Double(milliseconds) / 1_000
        count += 1
        sum += seconds
        minimum = min(minimum ?? seconds, seconds)
        maximum = max(maximum ?? seconds, seconds)
    }

    func series(named name: String) -> HostwrightMetricSeries? {
        guard count > 0 else { return nil }
        return HostwrightMetricSeries(
            name: name,
            type: .summary,
            summary: HostwrightMetricSummary(
                count: count, sum: sum, minimum: minimum, maximum: maximum, mean: sum / Double(count)
            )
        )
    }
}
