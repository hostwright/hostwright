import HostwrightCore

public enum WorkerSleepStatus: Equatable, Sendable {
    case enabled, disabled, unavailable
}

extension DoctorSystemProbe {
    public static func workerSleepStatus() -> WorkerSleepStatus {
        guard let result = try? SecureSubprocessRunner().run(SecureSubprocessRequest(
            executablePath: "/usr/bin/pmset", arguments: ["-g", "custom"],
            environment: SecureSubprocessEnvironment.currentUser, workingDirectory: "/",
            timeoutMilliseconds: 3_000, maximumStandardOutputBytes: 16_384, maximumStandardErrorBytes: 4_096
        )), result.exitStatus == 0, !result.standardOutputTruncated else { return .unavailable }
        return sleepStatus(from: String(decoding: result.standardOutput, as: UTF8.self))
    }

    static func sleepStatus(from output: String) -> WorkerSleepStatus {
        var profiles = Set<Substring>()
        var hasTimer = false
        var enabled = false
        for line in output.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard let first = fields.first else { continue }
            if line.first?.isWhitespace == false, fields.last?.last == ":" {
                guard (profiles.isEmpty || hasTimer), profiles.insert(line).inserted else { return .unavailable }
                hasTimer = false
                continue
            }
            guard first == "sleep" else { continue }
            guard !profiles.isEmpty, !hasTimer, fields.count >= 2, let minutes = Int(fields[1]), minutes >= 0 else {
                return .unavailable
            }
            hasTimer = true
            enabled = enabled || minutes > 0
        }
        guard hasTimer else { return .unavailable }
        return enabled ? .enabled : .disabled
    }
}
