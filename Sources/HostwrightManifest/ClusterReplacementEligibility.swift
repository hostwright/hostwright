extension HostwrightService {
    package var permitsIsolatedReplacement: Bool {
        volumes.isEmpty && secretEnv.isEmpty && hostAccess.isEmpty
            && !mounts.contains { $0.kind == .volume || $0.kind == .bind }
    }
}
