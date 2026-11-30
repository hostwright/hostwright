import HostwrightCLI
import HostwrightCluster
import HostwrightCore
import HostwrightDaemonCore
import HostwrightState
@preconcurrency import Security

extension HostwrightDaemonControlService {
  static func configureClusterControl(
    role: DaemonRole, store: SQLiteStateStore, clusterKeychain: SecKeychain?, environment: inout CLIEnvironment
  ) -> ClusterEnrollmentAuthority? {
    environment.initializeCluster = nil
    environment.issueClusterInvitation = nil
    environment.joinClusterWorker = nil
    environment.clusterWorkerReset = role == .worker ? ClusterWorkerReset(store: store, keychain: clusterKeychain) : nil
    environment.clusterNodeRoster = nil
    environment.clusterWorkerRemovals = nil
    let enrollmentAuthority: ClusterEnrollmentAuthority?
    if role == .control {
      environment.clusterNodeRoster = ClusterNodeRepository(store: store)
      environment.clusterWorkerRemovals = ClusterWorkerRemovalRepository(store: store)
      let bootstrap: ClusterControlBootstrap
      if let clusterKeychain {
        bootstrap = ClusterControlBootstrap(store: store, keychain: clusterKeychain)
        enrollmentAuthority = ClusterEnrollmentAuthority(store: store, keychain: clusterKeychain)
      } else {
        bootstrap = ClusterControlBootstrap(store: store)
        enrollmentAuthority = ClusterEnrollmentAuthority(store: store)
      }
      environment.initializeCluster = {
        do {
          return try bootstrap.initialize()
        } catch let error as ClusterCertificateLifecycleError {
          throw HostwrightDiagnostic(code: .daemonUnavailable, message: error.description)
        }
      }
    } else {
      enrollmentAuthority = nil
    }
    return enrollmentAuthority
  }
}
