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
    private let shutdownToken: DaemonShutdownToken
    private let configurationMonitor: DaemonConfigurationChangeMonitor?
    private let formatter = ISO8601DateFormatter()

    public init(
        shutdownToken: DaemonShutdownToken,
        configurationMonitor: DaemonConfigurationChangeMonitor? = nil
    ) {
        self.shutdownToken = shutdownToken
        self.configurationMonitor = configurationMonitor
    }

    public func timestamp() -> String {
        formatter.string(from: Date())
    }

    public func sleep(seconds: Int) async throws -> DaemonWakeReason {
        guard seconds > 0 else {
            if configurationMonitor?.consumePendingChange() == true {
                return .configurationChanged
            }
            return shutdownToken.isShutdownRequested ? .shutdownRequested : .scheduled
        }

        for _ in 0..<seconds {
            for _ in 0..<10 {
                if shutdownToken.isShutdownRequested {
                    return .shutdownRequested
                }
                if configurationMonitor?.consumePendingChange() == true {
                    return .configurationChanged
                }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        return shutdownToken.isShutdownRequested ? .shutdownRequested : .scheduled
    }
}
