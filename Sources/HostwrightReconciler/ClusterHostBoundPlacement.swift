import HostwrightManifest
import HostwrightScheduler

extension HostwrightService {
    package var clusterControlHostFeatures: [SchedulerControlHostFeature] {
        var features: [SchedulerControlHostFeature] = []
        if mounts.contains(where: { $0.kind == .bind }) {
            features.append(.bindMount)
        }
        if !hostAccess.isEmpty {
            features.append(.hostAccess)
        }
        if secretEnv.values.contains(where: { $0.providerKind == .localFile || $0.providerKind == .environmentFile }) {
            features.append(.fileSecret)
        }
        return features
    }
}
