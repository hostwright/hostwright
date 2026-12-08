import Foundation
import HostwrightDaemonCore

enum DaemonClusterRecoveryLoop {
    typealias ClockSample = (elapsed: ContinuousClock.Instant, running: SuspendingClock.Instant)

    static func run(
        wait: (Int) async throws -> DaemonWakeReason = waitForNextPass,
        sampleClocks: () -> ClockSample = { (.now, .now) },
        reconcile: (UUID?) async throws -> UUID?
    ) async {
        var cursor: UUID?
        var previous = sampleClocks()
        while !Task.isCancelled {
            do { cursor = try await reconcile(cursor) }
            catch is CancellationError { return }
            catch { cursor = nil }
            guard !Task.isCancelled else { return }
            let afterReconcile = sampleClocks()
            if suspended(from: previous, to: afterReconcile) {
                cursor = nil
                previous = afterReconcile
                continue
            }
            do {
                let reason = try await wait(cursor == nil ? 5 : 1)
                guard reason != .shutdownRequested else { return }
                let afterWait = sampleClocks()
                if reason == .systemWake || suspended(from: afterReconcile, to: afterWait) {
                    cursor = nil
                }
                previous = afterWait
            } catch { return }
        }
    }

    private static func waitForNextPass(seconds: Int) async throws -> DaemonWakeReason {
        try await Task.sleep(for: .seconds(seconds), clock: ContinuousClock())
        return .scheduled
    }

    private static func suspended(from start: ClockSample, to end: ClockSample) -> Bool {
        let elapsed = start.elapsed.duration(to: end.elapsed)
        let running = start.running.duration(to: end.running)
        return elapsed - running > .milliseconds(500)
    }
}
