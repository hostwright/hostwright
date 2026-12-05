import Foundation

public enum DaemonWakeReason: String, Equatable, Sendable {
    case scheduled
    case configurationChanged
    case systemWake
    case shutdownRequested
}

public protocol DaemonClock: AnyObject {
    func timestamp() -> String
    func sleep(seconds: Int) async throws -> DaemonWakeReason
}

public final class SystemDaemonClock: DaemonClock {
    typealias ClockSample = (elapsed: ContinuousClock.Instant, running: SuspendingClock.Instant)

    private let shutdownToken: DaemonShutdownToken
    private let configurationMonitor: DaemonConfigurationChangeMonitor?
    private let sampleClocks: () -> ClockSample
    private let sleepTick: () async throws -> Void
    private var lastClockSample: ClockSample
    private let formatter = ISO8601DateFormatter()

    public convenience init(
        shutdownToken: DaemonShutdownToken,
        configurationMonitor: DaemonConfigurationChangeMonitor? = nil
    ) {
        self.init(
            shutdownToken: shutdownToken, configurationMonitor: configurationMonitor,
            sampleClocks: { (.now, .now) }, sleepTick: { try await Task.sleep(for: .milliseconds(100)) }
        )
    }

    init(
        shutdownToken: DaemonShutdownToken, configurationMonitor: DaemonConfigurationChangeMonitor? = nil,
        sampleClocks: @escaping () -> ClockSample, sleepTick: @escaping () async throws -> Void
    ) {
        self.shutdownToken = shutdownToken
        self.configurationMonitor = configurationMonitor
        self.sampleClocks = sampleClocks
        self.sleepTick = sleepTick
        lastClockSample = sampleClocks()
    }

    public func timestamp() -> String {
        formatter.string(from: Date())
    }

    public func sleep(seconds: Int) async throws -> DaemonWakeReason {
        let started = sampleClocks()
        defer { lastClockSample = sampleClocks() }
        if shutdownToken.isShutdownRequested { return .shutdownRequested }
        if suspended(from: lastClockSample, to: started) { return .systemWake }
        let requested = Duration.seconds(max(0, seconds))
        var current = started
        while true {
            if shutdownToken.isShutdownRequested { return .shutdownRequested }
            if suspended(from: started, to: current) { return .systemWake }
            if configurationMonitor?.consumePendingChange() == true { return .configurationChanged }
            if started.elapsed.duration(to: current.elapsed) >= requested { return .scheduled }
            try await sleepTick()
            current = sampleClocks()
        }
    }

    private func suspended(from started: ClockSample, to current: ClockSample) -> Bool {
        let elapsed = started.elapsed.duration(to: current.elapsed)
        let running = started.running.duration(to: current.running)
        return elapsed - running >= .seconds(1)
    }
}
