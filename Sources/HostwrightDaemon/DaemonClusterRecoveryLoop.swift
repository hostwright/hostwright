import Foundation
import HostwrightDaemonCore

enum DaemonClusterRecoveryLoop {
    static func run(
        wait: (Int) async throws -> DaemonWakeReason = waitForNextPass,
        reconcile: (UUID?) async throws -> UUID?
    ) async {
        var cursor: UUID?
        while !Task.isCancelled {
            do { cursor = try await reconcile(cursor) }
            catch is CancellationError { return }
            catch { cursor = nil }
            guard !Task.isCancelled else { return }
            do {
                switch try await wait(cursor == nil ? 5 : 1) {
                case .systemWake: cursor = nil
                case .shutdownRequested: return
                case .scheduled, .configurationChanged: break
                }
            } catch { return }
        }
    }

    private static func waitForNextPass(seconds: Int) async throws -> DaemonWakeReason {
        let continuous = ContinuousClock()
        let suspending = SuspendingClock()
        let start = continuous.now
        let awakeStart = suspending.now
        try await Task.sleep(for: .seconds(seconds), clock: continuous)
        let asleep = start.duration(to: continuous.now) - awakeStart.duration(to: suspending.now)
        return asleep > .milliseconds(500) ? .systemWake : .scheduled
    }
}
