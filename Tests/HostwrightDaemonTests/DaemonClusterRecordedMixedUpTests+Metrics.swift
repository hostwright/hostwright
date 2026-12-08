#if HOSTWRIGHT_TEST_RUNTIME
import Foundation
import HostwrightObservability
import XCTest
@testable import HostwrightDaemon
@testable import HostwrightState

extension DaemonClusterRecordedMixedUpTests {
    func collectAssignmentEvents(
        store: SQLiteStateStore, links: DaemonClusterControlLinks, link: DaemonClusterControlLinks.Link,
        operation: UUID, after cursor: String? = nil
    ) async throws -> HostwrightEventStreamPage {
        try await DaemonClusterRemoteEvents(store: store, links: links).collect(link)
        let page = try ClusterRemoteEventRepository(store: store).retainedPage(node: link.target.nodeUUID, after: cursor, pageSize: 32)
        XCTAssertNil(page.retentionGap)
        let assignments = page.events.filter { $0.clusterOperationUUID == operation }
        XCTAssertEqual(assignments.map(\.event.type), [ClusterEventKind.assignmentAccepted.rawValue, ClusterEventKind.assignmentCompleted.rawValue])
        return page
    }

    func requireClusterMetrics(
        control: SQLiteStateStore, worker: SQLiteStateStore, node: UUID, linkOperation: UUID, assignments: Set<UUID>
    ) throws {
        let controlEvents = try control.events.loadAll()
        for events in [controlEvents, try worker.events.loadAll()] {
            let heartbeats = events.filter { $0.type == ClusterEventKind.linkHeartbeat.rawValue }
                .compactMap(ClusterEventPayload.decode)
            XCTAssertEqual(heartbeats.map(\.clusterOperationUUID), [linkOperation, linkOperation])
            XCTAssertEqual(Set(heartbeats.map(\.nodeUUID)), [node])
        }

        let completionSamples = controlEvents.filter { $0.type == ClusterEventKind.assignmentCompleted.rawValue }
            .compactMap(ClusterEventPayload.decode)
            .filter { $0.assignmentLatencyMilliseconds != nil }
        let remote = completionSamples.filter { $0.nodeUUID == node }
        XCTAssertEqual(remote.count, assignments.count)
        XCTAssertEqual(Set(remote.map(\.clusterOperationUUID)), assignments)

        let snapshot = try StateMetricsService(store: control).snapshot()
        let metrics = Dictionary(uniqueKeysWithValues: snapshot.series
            .filter { $0.name.hasPrefix("hostwright_cluster_") }.map { ($0.name, $0) })
        XCTAssertEqual(metrics[ClusterMetric.roundTrip]?.summary?.count, 2)
        XCTAssertEqual(metrics[ClusterMetric.heartbeatAge]?.summary?.count, 1)
        XCTAssertEqual(metrics[ClusterMetric.heartbeatAge]?.summary?.sum, 60)
        XCTAssertGreaterThan(try XCTUnwrap(metrics[ClusterMetric.transferredBytes]?.value), 0)
        XCTAssertNotNil(metrics[ClusterMetric.openStreams]?.value)
        XCTAssertEqual(metrics[ClusterMetric.assignmentLatency]?.summary?.count, UInt64(completionSamples.count))
    }
}
#endif
