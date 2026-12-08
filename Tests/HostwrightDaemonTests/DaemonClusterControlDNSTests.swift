import Foundation
@testable import HostwrightState
@testable import HostwrightDaemon
import XCTest

final class DaemonClusterControlDNSTests: XCTestCase {
    func testGatewayDNSRefusesRetiredCredentialWhileItsTransportIsCurrent() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-control-dns-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        let workerStore = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        try store.migrate()
        try workerStore.migrate()
        let worker = try MeasuredWorkerLink(controlStore: store)
        let links = DaemonClusterControlLinks()
        let repository = ClusterWorkerRemovalRepository(store: store)
        let dispatch = DaemonClusterWorkerLifecycleDispatch(repository: repository, links: links)

        try await worker.withSession(workerStore: workerStore) { session, _ in
            let link = DaemonClusterControlLinks.Link(target: .init(nodeUUID: worker.workerID, address: "127.0.0.1:4431",
                serverSHA256: session.worker.certificateSHA256), authority: worker.authority, session: session)
            try links.register(link, repository: repository)
            defer { links.discard(link) }
            XCTAssertNoThrow(try DaemonClusterControlDNS.requireCurrentSources([link], dispatch: dispatch, authority: worker.authority))
            try store.withValidatedConnection {
                try $0.run("UPDATE cluster_nodes SET server_certificate_sha256 = ? WHERE node_uuid = ?",
                           bindings: [.text(String(repeating: "e", count: 64)), .text(worker.workerID.uuidString.lowercased())])
            }
            XCTAssertTrue(links.areCurrent([link]))
            XCTAssertThrowsError(try DaemonClusterControlDNS.requireCurrentSources([link], dispatch: dispatch, authority: worker.authority)) {
                XCTAssertEqual($0 as? ClusterWorkerRemovalError, .workerDenied)
            }
        }
    }

    func testGatewayReadinessRejectsStaleFutureAndUnavailableFacts() throws {
        let now = Date(timeIntervalSince1970: 100)
        let target = try ClusterDependencyTarget(projectUUID: UUID(), nodeUUID: UUID(), placementID: UUID(),
            placementEpoch: 1, assignmentGeneration: 2)
        func ready(_ timestamp: Int64, state: ClusterDependencyState = .ready, resource: UUID? = UUID()) -> Bool {
            let fact = ClusterDependencyFact(clusterOperationUUID: UUID(), target: target, sequence: 1,
                state: state, observedAtMilliseconds: timestamp, resourceUUID: resource, restartVerified: nil)
            return DaemonClusterControlDNS.isReady(fact, now: now)
        }
        XCTAssertTrue(ready(85_000))
        XCTAssertTrue(ready(102_000))
        XCTAssertFalse(ready(84_999))
        XCTAssertFalse(ready(102_001))
        XCTAssertFalse(ready(100_000, state: .started))
        XCTAssertFalse(ready(100_000, resource: nil))
    }
}
