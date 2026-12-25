import Foundation
import Synchronization
import XCTest
@testable import HostwrightDaemon
@testable import HostwrightState

final class ClusterHeartbeatSamplingTests: XCTestCase {
    func testHeartbeatWaitsForShortStateFenceAndReportsCurrentNode() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("heartbeat-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SQLiteStateStore(path: root.appendingPathComponent("state.sqlite").path)
        try store.migrate()
        let id = UUID()
        let sampler = ClusterControlCapacitySampler(store: store)
        let before = try sampler.measure(nodeID: id)
        let entered = DispatchSemaphore(value: 0)
        let released = DispatchSemaphore(value: 0)
        let failure = Mutex<String?>(nil)
        DispatchQueue.global().async {
            defer { released.signal() }
            do {
                try StateAccessCoordinator(configuration: store.configuration).withLock(.write) {
                    entered.signal()
                    Thread.sleep(forTimeInterval: 0.55)
                }
            } catch {
                failure.withLock { $0 = String(describing: error) }
            }
        }
        defer {
            XCTAssertEqual(released.wait(timeout: .now() + 5), .success)
            XCTAssertNil(failure.withLock { $0 })
        }
        guard entered.wait(timeout: .now() + 5) == .success else { return XCTFail("Missing state fence") }
        let after = try ClusterControlCapacitySampler.sampleWorker(store: store) {
            try sampler.measure(nodeID: id)
        }
        XCTAssertEqual(after.capacity, before.capacity)
        XCTAssertGreaterThan(after.pressure.generation, before.pressure.generation)
        XCTAssertEqual(after.pressure, try store.schedulerAdmissions.hostPressure(nodeID: id))
    }

    func testGenerationCollisionResamplesOnceAndUsesFreshObservation() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("heartbeat-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SQLiteStateStore(path: root.appendingPathComponent("state.sqlite").path)
        try store.migrate()
        let sampler = ClusterControlCapacitySampler(store: store)
        let id = UUID()
        var calls = 0
        let report = try ClusterControlCapacitySampler.sampleWorker(store: store) {
            calls += 1
            let sample = try sampler.measure(nodeID: id)
            if calls == 1 { throw SchedulerPressureAuthorityError.staleGeneration }
            return sample
        }
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(report.pressure.generation, 2)
        XCTAssertEqual(report.pressure, try store.schedulerAdmissions.hostPressure(nodeID: id))
    }

    func testRepeatedCollisionAndOtherSamplingErrorsFailClosed() {
        let store = SQLiteStateStore(path: "/unused")
        for error in [SchedulerPressureAuthorityError.staleGeneration, .invalidPolicyState, .persistenceFailed] {
            var calls = 0
            XCTAssertThrowsError(try ClusterControlCapacitySampler.sampleWorker(store: store) {
                calls += 1
                throw error
            }) { caught in
                XCTAssertEqual(caught as? SchedulerPressureAuthorityError, error)
            }
            XCTAssertEqual(calls, error == .staleGeneration ? 2 : 1)
        }
    }

    func testWorkerSamplingDoesNotRetryStaleAdmissionInputs() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("worker-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SQLiteStateStore(path: root.appendingPathComponent("state.sqlite").path)
        try store.migrate()
        var calls = 0
        XCTAssertThrowsError(try ClusterControlCapacitySampler.sampleWorker(store: store) {
            calls += 1
            throw SchedulerAdmissionError.staleInput(field: "apply-authority")
        }) { error in
            XCTAssertEqual((error as? SchedulerAdmissionError)?.stableKey, "stale-input:apply-authority")
        }
        XCTAssertEqual(calls, 1)
    }
}
