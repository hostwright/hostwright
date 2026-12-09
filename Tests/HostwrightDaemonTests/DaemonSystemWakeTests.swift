import XCTest

@testable import HostwrightDaemonCore

final class DaemonSystemWakeTests: XCTestCase {
    func testSuspendingClockDistinguishesWakeFromSchedulerDelay() async throws {
        let start = (elapsed: ContinuousClock.now, running: SuspendingClock.now)
        var ticks = 0
        let clock = SystemDaemonClock(shutdownToken: DaemonShutdownToken(), sampleClocks: {
            (start.elapsed.advanced(by: .milliseconds(ticks * 100) + (ticks >= 2 ? .seconds(31) : .zero)),
             start.running.advanced(by: .milliseconds(ticks * 100)))
        }, sleepTick: { ticks += 1 })
        let afterWake = try await clock.sleep(seconds: 5)
        XCTAssertEqual(afterWake, .systemWake)
        XCTAssertEqual(ticks, 2)

        ticks = 0
        let delayed = SystemDaemonClock(shutdownToken: DaemonShutdownToken(), sampleClocks: {
            (start.elapsed.advanced(by: .seconds(ticks * 31)), start.running.advanced(by: .seconds(ticks * 31)))
        }, sleepTick: { ticks += 1 })
        let afterRunning = try await delayed.sleep(seconds: 1)
        XCTAssertEqual(afterRunning, .scheduled)
        XCTAssertEqual(ticks, 1)
    }

    func testSuspensionBetweenIterationsWakesWithoutWaitingForAnotherTick() async throws {
        let start = (elapsed: ContinuousClock.now, running: SuspendingClock.now)
        var ticks = 0
        var suspended: Duration = .zero
        let clock = SystemDaemonClock(shutdownToken: DaemonShutdownToken(), sampleClocks: {
            (start.elapsed.advanced(by: .milliseconds(ticks * 100) + suspended),
             start.running.advanced(by: .milliseconds(ticks * 100)))
        }, sleepTick: { ticks += 1 })
        let first = try await clock.sleep(seconds: 1)
        XCTAssertEqual(first, .scheduled)
        suspended = .seconds(12)
        let afterWake = try await clock.sleep(seconds: 5)
        XCTAssertEqual(afterWake, .systemWake)
        XCTAssertEqual(ticks, 10)
        let resumed = try await clock.sleep(seconds: 1)
        XCTAssertEqual(resumed, .scheduled)
    }

    func testSuspensionAfterTheLastExaminedSampleIsReportedOnTheNextPass() async throws {
        let start = (elapsed: ContinuousClock.now, running: SuspendingClock.now)
        var reads = 0
        let clock = SystemDaemonClock(shutdownToken: DaemonShutdownToken(), sampleClocks: {
            reads += 1
            return (start.elapsed.advanced(by: reads >= 3 ? .seconds(12) : .zero), start.running)
        }, sleepTick: {
            XCTFail("The completed cadence and the next wake should both return immediately.")
            throw CancellationError()
        })

        let scheduled = try await clock.sleep(seconds: 0)
        XCTAssertEqual(scheduled, .scheduled)
        let wake = try await clock.sleep(seconds: 5)
        XCTAssertEqual(wake, .systemWake)
    }

    func testShutdownTakesPriorityOverWakeDuringTick() async throws {
        let start = (elapsed: ContinuousClock.now, running: SuspendingClock.now)
        let shutdown = DaemonShutdownToken()
        let clock = SystemDaemonClock(shutdownToken: shutdown, sampleClocks: {
            (start.elapsed.advanced(by: .seconds(shutdown.isShutdownRequested ? 31 : 0)), start.running)
        }, sleepTick: { shutdown.requestShutdown() })
        let reason = try await clock.sleep(seconds: 5)
        XCTAssertEqual(reason, .shutdownRequested)
    }
}
