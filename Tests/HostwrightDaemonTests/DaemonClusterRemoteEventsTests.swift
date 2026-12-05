import Foundation
@testable import HostwrightCluster
import HostwrightControlPlane
import HostwrightCore
@testable import HostwrightDaemon
@testable import HostwrightState
import XCTest

final class DaemonClusterRemoteEventsTests: XCTestCase {
    func testAuthenticatedWorkerEventsResumeAcrossReopenedStoresAndFreshLink() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hostwright-worker-event-replay-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let control = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        let worker = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        try control.migrate()
        try worker.migrate()
        let fixture = try MeasuredWorkerLink(controlStore: control, workerStore: worker)
        let node = fixture.workerID

        func collect(from workerStore: SQLiteStateStore, into controlStore: SQLiteStateStore, count: Int) async throws {
            let credential = try ClusterWorkerMembershipRepository(store: workerStore).workerCredential()
            try await fixture.withSession(workerStore: workerStore, events: { bytes, session in
                try await DaemonClusterRemoteEvents.serve(bytes, session: session, store: workerStore, credential: credential)
            }) { session, timeout in
                let report = try await session.readCapacity(timeout: timeout)
                try ClusterNodeRepository(store: controlStore).recordWorkerReport(report, authenticatedWorker: .init(
                    clusterUUID: fixture.authority.clusterUUID, nodeUUID: node, certificateGeneration: fixture.authority.authorityGeneration,
                    authoritySHA256: session.worker.authorityCertificateSHA256, presentedLeaf: .server(session.worker.certificateSHA256)
                ), authority: fixture.authority)
                let links = DaemonClusterControlLinks()
                let endpoint = try XCTUnwrap(ClusterWorkerEndpointRepository(store: controlStore).activeEndpoints(
                    generation: fixture.authority.authorityGeneration, after: nil, limit: 1, now: Date()
                ).first)
                let link = DaemonClusterControlLinks.Link(target: endpoint, authority: fixture.authority, session: session)
                try links.register(link, repository: ClusterWorkerRemovalRepository(store: controlStore))
                defer { links.discard(link) }
                let collector = DaemonClusterRemoteEvents(store: controlStore, links: links)
                try await collector.collect(link)
                try await collector.collect(link)
                let actual = try controlStore.withValidatedConnection(readOnly: true) {
                    try $0.query("SELECT event_id FROM cluster_remote_events ORDER BY received_sequence").compactMap { $0[0] }
                }
                XCTAssertEqual(actual, try workerStore.events.loadAll().map(\.id))
                XCTAssertEqual(actual.count, count)
            }
        }

        try worker.events.appendClusterEvent(.assignmentAccepted, operation: .init(), nodeUUID: node)
        try await collect(from: worker, into: control, count: 1)
        let reopenedWorker = SQLiteStateStore(configuration: worker.configuration)
        let reopenedControl = SQLiteStateStore(configuration: control.configuration)
        try reopenedWorker.events.appendClusterEvent(.assignmentRefused, operation: .init(), nodeUUID: node,
                                                     assignmentRefusal: .insufficientCapacity)
        try await collect(from: reopenedWorker, into: reopenedControl, count: 2)
    }

    func testEventWireBindsExactWorkerCursorAndAllowsVersionSkew() throws {
        let cluster = UUID()
        let node = UUID()
        let control = UUID()
        let leaf = String(repeating: "a", count: 64)
        let ca = String(repeating: "b", count: 64)
        let cursor = try HostwrightEventCursor(eventID: UUID().uuidString.lowercased(), eventSHA256: leaf).token
        let request = try DaemonClusterRemoteEvents.Request(
            nodeUUID: node, controlNodeUUID: control, sessionEpoch: 4, certificateGeneration: 2,
            certificateSHA256: leaf, after: cursor, controlRelease: "9.8.7"
        )
        let bytes = try request.encode()
        XCTAssertEqual(bytes.first, 49)
        XCTAssertEqual(try DaemonClusterRemoteEvents.Request.decode(bytes), request)
        XCTAssertThrowsError(try DaemonClusterRemoteEvents.Request.decode(Data([46]) + Data(bytes.dropFirst())))
        XCTAssertThrowsError(try DaemonClusterRemoteEvents.Request.decode(bytes + Data([10])))
        XCTAssertThrowsError(try DaemonClusterRemoteEvents.Request(
            nodeUUID: node, controlNodeUUID: control, sessionEpoch: 4, certificateGeneration: 2,
            certificateSHA256: leaf, after: HostwrightEventCursor.beginning
        ))
        let identity = try ClusterCertificateIdentity(
            clusterID: ClusterID(uuid: cluster), nodeID: ClusterNodeID(uuid: node),
            role: .nodeAgentServer, generation: ClusterCertificateGeneration(2)
        )
        func peer(_ sha: String) -> ClusterCertificatePeer {
            ClusterCertificatePeer(identity: identity, certificateSHA256: sha, authorityCertificateSHA256: ca,
                                   p256X963PublicKey: Data([1]), notValidBeforeMilliseconds: 1, notValidAfterMilliseconds: 100)
        }
        let reply = try DaemonClusterRemoteEvents.Reply(
            request: request, payload: .cursorIntegrityMismatch, workerRelease: "9.8.6"
        ).encode()
        XCTAssertEqual(try DaemonClusterRemoteEvents.Reply.decode(reply, for: request, worker: peer(leaf), release: "9.8.6").payload,
                       .cursorIntegrityMismatch)
        XCTAssertThrowsError(try DaemonClusterRemoteEvents.Reply.decode(reply, for: request, worker: peer(ca), release: "9.8.6"))
        XCTAssertThrowsError(try DaemonClusterRemoteEvents.Reply.decode(reply, for: request, worker: peer(leaf), release: "9.8.7"))
        let another = try DaemonClusterRemoteEvents.Request(
            nodeUUID: node, controlNodeUUID: control, sessionEpoch: 4, certificateGeneration: 2,
            certificateSHA256: leaf, after: cursor, controlRelease: "9.8.7"
        )
        XCTAssertNotEqual(request.requestUUID, another.requestUUID)
        XCTAssertThrowsError(try DaemonClusterRemoteEvents.Reply.decode(reply, for: another, worker: peer(leaf), release: "9.8.6")) {
            XCTAssertEqual($0 as? ClusterRemoteEventError, .invalidPage)
        }
    }
}
