import Foundation
import XCTest
@testable import HostwrightDaemon

final class DaemonClusterRecoveryLoopTests: XCTestCase {
    func testClusterRecoveryUsesItsContinuationUntilWakeThenStartsOver() async {
        let first = UUID()
        let second = UUID()
        var cursors: [UUID?] = []
        var delays: [Int] = []
        await DaemonClusterRecoveryLoop.run(wait: { delay in
            delays.append(delay)
            switch delays.count {
            case 1: return .scheduled
            case 2: return .systemWake
            default: return .shutdownRequested
            }
        }, reconcile: { cursor in
            cursors.append(cursor)
            switch cursors.count {
            case 1: return first
            case 2: return second
            default: return nil
            }
        })
        XCTAssertEqual(cursors, [nil, first, nil])
        XCTAssertEqual(delays, [1, 1, 5])
    }

    func testWakeDuringReconciliationOrWaitDropsTheOldContinuation() async {
        let start = (elapsed: ContinuousClock.now, running: SuspendingClock.now)
        var suspended: Duration = .zero
        var running: Duration = .zero
        var cursors: [UUID?] = []
        var delays: [Int] = []

        await DaemonClusterRecoveryLoop.run(wait: { delay in
            delays.append(delay)
            if delays.count == 1 {
                suspended += .seconds(12)
                return .scheduled
            }
            return .shutdownRequested
        }, sampleClocks: {
            (start.elapsed.advanced(by: running + suspended), start.running.advanced(by: running))
        }, reconcile: { cursor in
            cursors.append(cursor)
            running += .seconds(3)
            switch cursors.count {
            case 1:
                suspended += .seconds(20)
                return UUID()
            case 2:
                return UUID()
            default:
                return nil
            }
        })

        XCTAssertEqual(cursors, [nil, nil, nil])
        XCTAssertEqual(delays, [1, 5])
    }
}
