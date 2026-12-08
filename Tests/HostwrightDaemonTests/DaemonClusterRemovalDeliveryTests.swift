import Foundation
import Synchronization
import XCTest
@testable import HostwrightDaemon
@testable import HostwrightState

final class DaemonClusterRemovalDeliveryTests: XCTestCase {
    func testRecoveryReplaysUnacknowledgedRemovalAfterControllerReopens() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-removal-recovery-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        try store.migrate()
        let worker = try MeasuredWorkerLink(controlStore: store)
        let repository = ClusterWorkerRemovalRepository(store: store)
        let removal = try repository.revokeWorker(worker.workerID, authority: worker.authority, operationUUID: UUID())
        let links = DaemonClusterControlLinks()
        let calls = Mutex<[ClusterWorkerRemovalIntent]>([])
        let offline = DaemonClusterRemovalDelivery(store: store, links: links) { intent, refs, commit in
            XCTAssertTrue(refs.isEmpty)
            XCTAssertNil(commit)
            calls.withLock { $0.append(intent) }
            throw Offline.worker
        }
        let first = try await offline.recoverOne(after: nil)
        XCTAssertEqual(first, worker.workerID)
        XCTAssertFalse(try repository.deliveryRecorded(removal))

        let reopened = SQLiteStateStore(configuration: store.configuration)
        let recovery = DaemonClusterRemovalDelivery(store: reopened, links: links) { intent, _, _ in
            calls.withLock { $0.append(intent) }
        }
        XCTAssertTrue(links.beginRemovalDelivery(removal.id))
        try await recovery.deliver(removal)
        XCTAssertEqual(calls.withLock { $0 }, [removal])
        links.endRemovalDelivery(removal.id)
        let end = try await recovery.recoverOne(after: first)
        XCTAssertNil(end)
        let retried = try await recovery.recoverOne(after: end)
        XCTAssertEqual(retried, worker.workerID)
        XCTAssertTrue(try ClusterWorkerRemovalRepository(store: reopened).deliveryRecorded(removal))
        let completed = try await recovery.recoverOne(after: nil)
        XCTAssertNil(completed)
        try await recovery.deliver(removal)
        XCTAssertEqual(calls.withLock { $0 }, [removal, removal])
    }

    private enum Offline: Error { case worker }
}
