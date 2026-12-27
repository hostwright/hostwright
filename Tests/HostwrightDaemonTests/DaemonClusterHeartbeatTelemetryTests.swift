import Foundation
import XCTest

@testable import HostwrightCluster
import HostwrightControlPlane
import HostwrightObservability
@testable import HostwrightDaemon
@testable import HostwrightState

final class DaemonClusterHeartbeatTelemetryTests: XCTestCase {
    func testReopenedControllerRedialsAnEnrolledWorkerWithItsStoredPin() async throws {
        try await withStores { control, worker in
            let fixture = try MeasuredWorkerLink(controlStore: control)
            func connect(_ store: SQLiteStateStore) async throws -> (String, UUID) {
                let links = DaemonClusterControlLinks()
                let roster = ClusterNodeRepository(store: store)
                return try await fixture.withLink(from: worker, into: store, dialFromRoster: true) { entry, _, _ in
                    XCTAssertNil(links.link(for: fixture.workerID))
                    let report = try await DaemonClusterHeartbeats.registerMeasuredLink(
                        entry, repository: ClusterWorkerRemovalRepository(store: store), roster: roster,
                        links: links, events: store.events, timeout: .seconds(5)
                    )
                    XCTAssertEqual(entry.session.worker.certificateSHA256, entry.target.serverSHA256)
                    XCTAssertEqual(try roster.load(nameOrUUID: fixture.workerID.uuidString)?.capacity, report)
                    XCTAssertEqual(links.link(for: fixture.workerID)?.id, entry.id)
                    links.discard(entry)
                    XCTAssertThrowsError(try entry.session.requireUnfenced())
                    return (entry.target.serverSHA256, entry.session.clusterOperationUUID)
                }
            }
            let original = try await connect(control)
            let restarted = try await connect(SQLiteStateStore(configuration: control.configuration))
            XCTAssertEqual(restarted.0, original.0)
            XCTAssertNotEqual(restarted.1, original.1)
        }
    }

    func testRetiredHeartbeatCannotRefreshRosterOrMetricsAfterSameCertificateReconnect() async throws {
        try await withStores { control, worker in
            let fixture = try MeasuredWorkerLink(controlStore: control)
            let roster = ClusterNodeRepository(store: control)
            let membership = ClusterWorkerRemovalRepository(store: control)
            let links = DaemonClusterControlLinks()
            let timeout = Duration.seconds(5)
            let identifier = fixture.workerID.uuidString
            let start = ContinuousClock.now

            try await fixture.withLink(from: worker, into: control) { original, _, _ in
                _ = try await DaemonClusterHeartbeats.registerMeasuredLink(
                    original, repository: membership, roster: roster, links: links, events: control.events,
                    timeout: timeout, sampleAt: start
                )
                let readiness = try XCTUnwrap(control.events.loadAll().last(where: { $0.type == ClusterEventKind.nodeConditionChanged.rawValue }))
                let payload = try XCTUnwrap(ClusterEventPayload.decode(readiness))
                XCTAssertEqual(payload.nodeCondition, .ready)
                XCTAssertEqual(payload.clusterOperationUUID, original.session.clusterOperationUUID)
                let delayed = try await original.session.readMeasuredCompatibleCapacity(timeout: timeout)
                try await fixture.withLink(from: worker, into: control) { replacement, _, _ in
                    try links.register(replacement, repository: membership)
                    defer { links.discard(replacement) }
                    XCTAssertNotEqual(original.id, replacement.id)
                    XCTAssertEqual(original.session.worker.certificateSHA256, replacement.session.worker.certificateSHA256)
                    let before = try XCTUnwrap(roster.load(nameOrUUID: identifier))
                    XCTAssertEqual(delayed.report.capacity.generation, try XCTUnwrap(before.capacity).capacity.generation)
                    let events = try control.events.loadAll()

                    XCTAssertThrowsError(try DaemonClusterHeartbeats.recordCurrentHeartbeat(
                        delayed, from: original, roster: roster, links: links, events: control.events, sampleAt: start.advanced(by: .seconds(62))
                    )) {
                        XCTAssertEqual($0 as? ClusterEnrolledLinkError, .unauthorizedPeer)
                    }
                    let unchanged = try XCTUnwrap(roster.load(nameOrUUID: identifier))
                    XCTAssertEqual(unchanged.condition, before.condition)
                    XCTAssertEqual(unchanged.capacity, before.capacity)
                    XCTAssertEqual(unchanged.lastHeartbeatAtMilliseconds, before.lastHeartbeatAtMilliseconds)
                    XCTAssertEqual(unchanged.capacityReceivedAtMilliseconds, before.capacityReceivedAtMilliseconds)
                    XCTAssertEqual(try control.events.loadAll(), events)

                    let latest = try await DaemonClusterHeartbeats.receiveHeartbeat(
                        replacement, roster: roster, links: links, events: control.events, timeout: timeout,
                        sampleAt: start.advanced(by: .seconds(63))
                    )
                    let current = try XCTUnwrap(roster.load(nameOrUUID: identifier))
                    XCTAssertEqual(current.capacity, latest)
                    XCTAssertEqual(current.condition, "Ready")
                    let sample = try XCTUnwrap(control.events.loadAll().last(where: { $0.type == ClusterEventKind.linkHeartbeat.rawValue }))
                    XCTAssertEqual(ClusterEventPayload.decode(sample)?.clusterOperationUUID, replacement.session.clusterOperationUUID)
                }
            }
        }
    }

    func testAuthenticatedHeartbeatRecordsExactPayloadAndLinkEvents() async throws {
        try await withStores { control, worker in
            let fixture = try MeasuredWorkerLink(controlStore: control)
            let measured = try await fixture.ingestMeasurement(from: worker, into: control)
            XCTAssertEqual(measured.capacity.nodeID, fixture.workerID)
        }
    }

    private func withStores(_ run: (SQLiteStateStore, SQLiteStateStore) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("hw-heartbeat-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let control = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        let worker = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        try control.migrate()
        try worker.migrate()
        try await run(control, worker)
    }
}

extension MeasuredWorkerLink {
    func withLink<Result>(
        from workerStore: SQLiteStateStore, into controlStore: SQLiteStateStore, dialFromRoster: Bool = false,
        _ run: (DaemonClusterControlLinks.Link, ClusterQUICLink, Task<Void, Error>) async throws -> Result
    ) async throws -> Result {
        try await withTransport(workerStore: workerStore, recordLinkEvents: true,
                                dialFromRoster: dialFromRoster ? controlStore : nil) { session, _, link, serving in
            let target = try XCTUnwrap(ClusterWorkerEndpointRepository(store: controlStore).activeEndpoints(
                generation: authority.authorityGeneration, after: nil, limit: 1, now: Date()
            ).first)
            let entry = DaemonClusterControlLinks.Link(target: target, authority: authority, session: session, events: controlStore.events)
            return try await run(entry, link, serving)
        }
    }

    func ingestMeasurement(from workerStore: SQLiteStateStore, into controlStore: SQLiteStateStore) async throws -> ClusterNodeCapacityReport {
        try await withLink(from: workerStore, into: controlStore) { entry, link, serving in
            let timeout = Duration.seconds(5)
            let session = entry.session
            let links = DaemonClusterControlLinks()
            let roster = ClusterNodeRepository(store: controlStore)
            let repository = ClusterWorkerRemovalRepository(store: controlStore)
            defer { links.discard(entry) }
            let start = ContinuousClock.now
            func receive(at elapsed: Int) async throws -> ClusterNodeCapacityReport {
                try await DaemonClusterHeartbeats.receiveHeartbeat(
                    entry, roster: roster, links: links, events: controlStore.events, timeout: timeout,
                    sampleAt: start.advanced(by: .seconds(elapsed))
                )
            }
            XCTAssertNil(links.link(for: workerID))
            let first = try await DaemonClusterHeartbeats.registerMeasuredLink(
                entry, repository: repository, roster: roster, links: links, events: controlStore.events, timeout: timeout, sampleAt: start
            )
            XCTAssertEqual(links.link(for: workerID)?.id, entry.id)
            XCTAssertEqual(try roster.load(nameOrUUID: workerID.uuidString)?.capacity, first)
            let ongoing = try await session.openStream(priority: .bulk)
            defer { ongoing.cancel() }
            let middle = try await receive(at: 2)
            let latestSample = try await receive(at: 60)
            let liveMetrics = try StateMetricsService(store: controlStore).snapshot().series
            XCTAssertEqual(liveMetrics.first { $0.name == ClusterMetric.openStreams }?.value, 1)
            let traceBytes = 2 * ClusterEnrolledHeartbeat.capacityHeaderBytes
            let expectedBytes = try [first, middle, latestSample].map {
                UInt64(traceBytes + (try ControlPlaneCanonicalJSON.encode($0)).count)
            }
            XCTAssertEqual(liveMetrics.first { $0.name == ClusterMetric.transferredBytes }?.value, expectedBytes.reduce(0, +))
            let report = try await receive(at: 61)
            let remainingBytes = UInt64(traceBytes + (try ControlPlaneCanonicalJSON.encode(report)).count)
            // The worker records the event after finishSending returns. Receiving the
            // reply does not guarantee the worker has finished that callback.
            let deadline = ContinuousClock.now.advanced(by: timeout)
            while try workerStore.events.loadAll().filter({ $0.type == ClusterEventKind.linkHeartbeat.rawValue }).count < 4,
                  ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            link.cancel()
            await link.waitForShutdown()
            links.discard(entry)
            links.discard(entry)
            let disconnectedMetrics = try StateMetricsService(store: controlStore).snapshot().series
            XCTAssertEqual(disconnectedMetrics.first { $0.name == ClusterMetric.openStreams }?.value, 0)
            XCTAssertEqual(disconnectedMetrics.first { $0.name == ClusterMetric.transferredBytes }?.value,
                           expectedBytes.reduce(remainingBytes, +))
            try await serving.value
            let controlEvents = try controlStore.events.loadAll()
            let workerEvents = try workerStore.events.loadAll()
            let lifecycle = [ClusterEventKind.linkConnected.rawValue, ClusterEventKind.linkDisconnected.rawValue]
            let controlLinkEvents = controlEvents.filter { lifecycle.contains($0.type) }
            let workerLinkEvents = workerEvents.filter { lifecycle.contains($0.type) }
            XCTAssertEqual(controlLinkEvents.map(\.type), lifecycle)
            XCTAssertEqual(workerLinkEvents.map(\.type), lifecycle)

            let heartbeats = controlEvents.filter { $0.type == ClusterEventKind.linkHeartbeat.rawValue }
            XCTAssertEqual(heartbeats.count, 2)
            let workerHeartbeats = workerEvents.filter { $0.type == ClusterEventKind.linkHeartbeat.rawValue }
            XCTAssertEqual(workerHeartbeats.count, 4)
            let workerSamples = try workerHeartbeats.map { try XCTUnwrap(ClusterEventPayload.decode($0)) }
            XCTAssertTrue(workerSamples.allSatisfy { $0.link == nil })
            let payloads = try (heartbeats + controlLinkEvents + workerLinkEvents + workerHeartbeats).map {
                try XCTUnwrap(ClusterEventPayload.decode($0))
            }
            XCTAssertTrue(payloads.allSatisfy { $0.clusterOperationUUID == session.clusterOperationUUID && $0.nodeUUID == workerID })
            let samples = payloads.prefix(heartbeats.count).compactMap(\.link)
            let disconnection = try XCTUnwrap(controlLinkEvents.last.flatMap(ClusterEventPayload.decode))
            XCTAssertEqual(disconnection.link, .init(bytesTransferred: remainingBytes))
            XCTAssertEqual(samples.count, 2)
            XCTAssertTrue(samples.allSatisfy { $0.roundTripMilliseconds != nil })
            XCTAssertNil(samples.first?.heartbeatAgeMilliseconds)
            XCTAssertEqual(samples.last?.heartbeatAgeMilliseconds, 58_000)
            XCTAssertEqual(samples.map(\.openStreams), [0, 1])
            XCTAssertEqual(samples.map(\.bytesTransferred), [expectedBytes[0], expectedBytes[1] + expectedBytes[2]])
            return report
        }
    }
}
