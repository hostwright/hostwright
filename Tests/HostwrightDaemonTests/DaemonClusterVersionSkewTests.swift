import Foundation
import HostwrightCore
import HostwrightObservability
import Synchronization
import XCTest
@testable import HostwrightCluster
@testable import HostwrightDaemon
@testable import HostwrightState

final class DaemonClusterVersionSkewTests: XCTestCase {
    func testSkewedWorkerKeepsObservationsAndResumesAssignmentsAfterMatchingReconnect() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("hw-version-skew-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }

        let control = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        let worker = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        try control.migrate()
        try worker.migrate()
        let fixture = try MeasuredWorkerLink(controlStore: control)
        let workerID = fixture.workerID
        _ = try fixture.installMembership(in: worker)
        let roster = ClusterNodeRepository(store: control)
        let membership = ClusterWorkerRemovalRepository(store: control)
        let links = DaemonClusterControlLinks()
        let operation = UUID()
        let binding = try ClusterAssignmentBinding(
            assignmentUUID: UUID(), projectUUID: UUID(), generation: 1, fencingToken: UUID(),
            manifestSHA256: String(repeating: "a", count: 64), placementMapSHA256: String(repeating: "b", count: 64),
            nodePlanSHA256: String(repeating: "c", count: 64)
        )
        let placement = try ClusterDependencyTarget(projectUUID: binding.projectUUID, nodeUUID: workerID, placementID: UUID(),
            placementEpoch: 1, assignmentGeneration: binding.generation)
        let instance = UUID()
        let observation = ClusterReplicaObservation(target: placement, observation: .init(
            lifecycle: .running, resourceUUID: placement.placementID, health: .init(availability: .notConfigured),
            observedAtMilliseconds: try ClusterEnrollmentToken.milliseconds(Date()), runtimeInstanceUUID: instance
        ))
        let status = try ClusterWorkerReadinessCollection(targetNodeUUID: workerID, operationUUID: operation, binding: binding, targets: [placement])
        let generation = ClusterWorkerGenerationRequest(targetNodeUUID: workerID, projectUUID: binding.projectUUID, clusterOperationUUID: operation)
        let handled = Mutex<[UUID]>([])
        try worker.events.appendClusterEvent(.assignmentCompleted, operation: .init(clusterOperationUUID: operation), nodeUUID: workerID)
        let sampler = ClusterControlCapacitySampler(store: worker)
        let olderRelease = HostwrightIdentity.version == "0.0.1" ? "0.0.2" : "0.0.1"

        func withWorker<Result>(release: String, _ run: (DaemonClusterControlLinks.Link, Duration) async throws -> Result) async throws -> Result {
            try await fixture.withTransport(
                workerStore: worker, observeReplicas: { _, _ in [observation] },
                collectEvents: { query, _, _ in .page(try ClusterRemoteEventPage.readWorker(store: worker, node: workerID, after: query.after)) },
                acceptedGeneration: { request, _ in
                    handled.withLock { $0.append(request.requestUUID) }
                    return nil
                }, capacityReport: {
                    let measured = try sampler.measure(nodeID: workerID)
                    return try .init(capacity: measured.capacity, pressure: measured.pressure, productVersion: release)
                }
            ) { session, timeout, _, _ in
                let endpoint = try XCTUnwrap(ClusterWorkerEndpointRepository(store: control).activeEndpoints(
                    generation: fixture.authority.authorityGeneration, after: nil, limit: 1, now: Date()
                ).first)
                let link = DaemonClusterControlLinks.Link(target: endpoint, authority: fixture.authority, session: session, events: control.events)
                defer { links.discard(link) }
                let report = try await DaemonClusterHeartbeats.registerMeasuredLink(link,
                    repository: membership, roster: roster, links: links, events: control.events, timeout: timeout)
                XCTAssertEqual(report.productVersion, release)
                return try await run(link, timeout)
            }
        }

        let previous = try await withWorker(release: olderRelease) { link, timeout in
            let row = try XCTUnwrap(roster.load(nameOrUUID: workerID.uuidString))
            XCTAssertEqual(row.condition, "VersionSkew")
            let pastGrace = Date().addingTimeInterval(180)
            try ClusterHeartbeatRepository(store: control).refreshConditions(now: pastGrace)
            XCTAssertEqual(try roster.load(nameOrUUID: workerID.uuidString, now: pastGrace)?.condition, "VersionSkew")

            let samples = try await link.session.observeReplicas(status, timeout: timeout, authorize: {})
            XCTAssertEqual(samples, [observation])
            let events = try await link.session.collectEvents(.init(targetNodeUUID: workerID, after: nil), timeout: timeout)
            guard case .page(let page) = events else { throw ClusterRemoteEventError.invalidPage }
            let entries = try page.verifiedRecords(node: workerID).filter { $0.type == ClusterEventKind.assignmentCompleted.rawValue }
            XCTAssertEqual(entries.map { ClusterEventPayload.decode($0)?.clusterOperationUUID }, [operation])

            do {
                _ = try await link.session.acceptedGeneration(generation, timeout: timeout)
                XCTFail("Version skew must refuse assignment streams before reaching the worker.")
            } catch {
                XCTAssertEqual(error as? ClusterNodeSessionError, .versionSkew)
            }
            XCTAssertTrue(handled.withLock { $0.isEmpty })
            let image = try ClusterWorkerImagePullRequest(nodeUUID: workerID,
                reference: "registry.invalid/image@sha256:" + String(repeating: "a", count: 64),
                platform: "linux/arm64", provider: .automatic)
            do {
                _ = try await link.session.prepareImage(image, timeout: timeout, authorize: {})
                XCTFail("Version skew must refuse image preparation.")
            } catch {
                XCTAssertEqual(error as? ClusterNodeSessionError, .versionSkew)
            }
            XCTAssertThrowsError(try link.session.requireSecretWorker()) {
                XCTAssertEqual($0 as? ClusterNodeSessionError, .versionSkew)
            }
            return link.session.clusterOperationUUID
        }

        try await withWorker(release: HostwrightIdentity.version) { link, timeout in
            XCTAssertNotEqual(link.session.clusterOperationUUID, previous)
            XCTAssertEqual(try roster.load(nameOrUUID: workerID.uuidString)?.condition, "Ready")
            let samples = try await link.session.observeReplicas(status, timeout: timeout, authorize: {})
            XCTAssertEqual(samples.first?.observation?.runtimeInstanceUUID, instance)
            let report = try await link.session.acceptedGeneration(generation, timeout: timeout)
            XCTAssertNil(report)
            XCTAssertEqual(handled.withLock { $0 }, [generation.requestUUID])
            try link.session.requireSecretWorker()
        }
    }
}
