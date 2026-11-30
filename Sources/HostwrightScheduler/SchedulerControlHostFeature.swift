public enum SchedulerControlHostFeature: String, CaseIterable, Sendable {
    case bindMount = "control-host-bind-mount"
    case hostAccess = "control-host-access"
    case fileSecret = "control-host-file-secret"

    public var description: String {
        switch self {
        case .bindMount: "Bind mounts require the control Mac."
        case .hostAccess: "hostAccess requires the control Mac."
        case .fileSecret: "File-backed secrets require the control Mac."
        }
    }
}
