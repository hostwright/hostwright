import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightCore
import HostwrightDaemonCore
import HostwrightState
@preconcurrency import Security

extension HostwrightDaemonControlService {
  static func configureClusterControl(
    role: DaemonRole, store: SQLiteStateStore, clusterKeychain: SecKeychain?,
    links: DaemonClusterControlLinks, environment: inout CLIEnvironment
  ) -> ClusterEnrollmentAuthority? {
    environment.initializeCluster = nil
    environment.issueClusterInvitation = nil
    environment.joinClusterWorker = nil
    environment.clusterWorkerReset = role == .worker ? ClusterWorkerReset(store: store, keychain: clusterKeychain) : nil
    environment.clusterNodeRoster = nil
    environment.clusterWorkerRemovals = nil
    environment.revokeClusterWorker = nil
    let enrollmentAuthority: ClusterEnrollmentAuthority?
    if role == .control {
      environment.clusterNodeRoster = ClusterNodeRepository(store: store)
      let removals = ClusterWorkerRemovalRepository(store: store)
      let endpoints = ClusterWorkerEndpointRepository(store: store)
      environment.clusterWorkerRemovals = removals
      let bootstrap: ClusterControlBootstrap
      let enrollment: ClusterEnrollmentAuthority
      if let clusterKeychain {
        bootstrap = ClusterControlBootstrap(store: store, keychain: clusterKeychain)
        enrollment = ClusterEnrollmentAuthority(store: store, keychain: clusterKeychain)
      } else {
        bootstrap = ClusterControlBootstrap(store: store)
        enrollment = ClusterEnrollmentAuthority(store: store)
      }
      enrollmentAuthority = enrollment
      environment.revokeClusterWorker = { node, authority, operation in
        let probe: ClusterEnrolledHeartbeat.ControlSession?
        if links.link(for: node) == nil, let target = try? endpoints.endpoint(for: node) {
          probe = try? await DaemonClusterHeartbeats.connect(
            target, authority: authority, enrollment: enrollment, authorityRepository: removals, probeTimeout: .seconds(2)
          )
        } else {
          probe = nil
        }
        defer { probe?.cancel() }
        try Task.checkCancellation()
        let (intent, link) = try links.revoke(node, authority: authority, operation: operation, repository: removals)
        try? await (link?.session ?? probe)?.removeWorker(intent, timeout: .seconds(4))
        return intent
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

  static func clusterHeartbeats(
    store: SQLiteStateStore, control: ClusterEnrollmentAuthority?, worker: DaemonClusterEnrollment.Worker?,
    links: DaemonClusterControlLinks, environment: CLIEnvironment
  ) -> Task<Void, Never>? {
    if let control {
      return Task {
        await withTaskGroup(of: Void.self) { tasks in
          tasks.addTask { await DaemonClusterEnrollment.poll(control) }
          tasks.addTask { await DaemonClusterHeartbeats.control(store: store, enrollment: control, links: links) }
          await tasks.waitForAll()
        }
      }
    }
    guard let worker, let reset = environment.clusterWorkerReset else { return nil }
    let removal = ClusterWorkerRemovalHandler(reset: reset, runtime: environment.runtimeAdapterForProvider)
    return Task { await DaemonClusterHeartbeats.worker(store: store, enrollment: worker, removal: removal) }
  }
}
