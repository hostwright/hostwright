import Foundation
import HostwrightDaemonCore

final class ManualDaemonClock: DaemonClock {
    var timestamps: [String]
    var sleepDurations: [Int] = []
    var wakeReasons: [DaemonWakeReason]
    private let onSleep: (Int) throws -> Void

    init(
        timestamps: [String] = (0..<100).map { String(format: "2026-07-07T00:00:%02dZ", $0) },
        wakeReasons: [DaemonWakeReason] = [],
        onSleep: @escaping (Int) throws -> Void = { _ in }
    ) {
        self.timestamps = timestamps
        self.wakeReasons = wakeReasons
        self.onSleep = onSleep
    }

    func timestamp() -> String {
        if timestamps.isEmpty {
            return "2026-07-07T00:00:00Z"
        }
        return timestamps.removeFirst()
    }

    func sleep(seconds: Int) async throws -> DaemonWakeReason {
        sleepDurations.append(seconds)
        try onSleep(sleepDurations.count)
        if wakeReasons.isEmpty {
            return .scheduled
        }
        return wakeReasons.removeFirst()
    }
}

final class HookedDaemonClock: DaemonClock {
    private let onFirstSleep: () -> Void
    private var firstSleepPending = true
    private(set) var sleepDurations: [Int] = []

    init(onFirstSleep: @escaping () -> Void) {
        self.onFirstSleep = onFirstSleep
    }

    func timestamp() -> String {
        "2026-07-07T00:00:00Z"
    }

    func sleep(seconds: Int) async throws -> DaemonWakeReason {
        sleepDurations.append(seconds)
        if firstSleepPending {
            firstSleepPending = false
            onFirstSleep()
        }
        return .scheduled
    }
}
