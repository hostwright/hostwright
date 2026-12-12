import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightControlPlane
import HostwrightCore
import HostwrightDaemonCore
import HostwrightSecrets
import HostwrightState
@preconcurrency import Security

extension HostwrightDaemonControlService {
  static func configureClusterControl(
    role: DaemonRole, secretDeliveryEnabled: Bool = false, store: SQLiteStateStore, clusterKeychain: SecKeychain?,
    links: DaemonClusterControlLinks, authorization: DaemonClusterInitialUpAuthorization, auditRecorder: (any ControlSecurityAuditRecording)? = nil,
    schedulerContext: (@Sendable (String) -> LifecycleSchedulerContext)? = nil,
    environment: inout CLIEnvironment
  ) -> (ClusterEnrollmentAuthority?, DaemonClusterLifecycleCommand?) {
    environment.initializeCluster = nil
    environment.issueClusterInvitation = nil
    environment.joinClusterWorker = nil
    environment.rejoinWorkerUUID = nil
    environment.clusterWorkerReset = role == .worker ? ClusterWorkerReset(
      store: store, keychain: clusterKeychain, runtimeMode: environment.clusterWorkerResetRuntimeMode
    ) : nil
    environment.clusterRecoveryStatus = nil
    environment.clusterRecoveryChange = nil
    environment.runClusterCleanup = nil
    environment.clusterSecretDeliveryEnabled = secretDeliveryEnabled && role != .standalone
    // Teardown still needs to remove managed bindings after delivery has been disabled.
    if role != .worker {
      environment.clusterWorkerSecretStorage = nil
    } else if !environment.clusterWorkerResetRuntimeMode.allowsRecordingInventory || clusterKeychain != nil {
      environment.clusterWorkerSecretStorage = .init(
        clusterKeychain.map { MacOSKeychainSecretStore(keychain: $0) } ?? MacOSKeychainSecretStore()
      )
    }
    environment.runClusterLifecycle = nil
    environment.clusterWorkerEvents = nil
    environment.clusterProjectStatus = nil
    environment.clusterAutoReplacementPolicy = nil
    environment.clusterReplacementStatus = nil
    environment.clusterReplicaLogScope = nil
    environment.readClusterReplicaLogs = nil
    environment.clusterReplicaExecScope = nil
    environment.executeClusterReplica = nil
    environment.pullClusterImage = nil
    environment.previewClusterDrain = nil
    environment.confirmClusterDrain = nil
    environment.clusterNodeRoster = nil
    environment.clusterWorkerRemovals = nil
    environment.revokeClusterWorker = nil
    let enrollmentAuthority: ClusterEnrollmentAuthority?
    let baseEnvironment = environment
    let controlEnvironment = schedulerContext.map { context -> @Sendable (String) -> CLIEnvironment in
      { subject in
        var local = baseEnvironment
        local.lifecycleScheduler = context(subject)
        return local
      }
    }
    let secretResolver: (@Sendable () -> any HostwrightSecretResolving)?
    if secretDeliveryEnabled {
      secretResolver = { baseEnvironment.secretResolver() }
    } else {
      secretResolver = nil
    }
    let lifecycle = role == .control ? DaemonClusterLifecycleCommand(
      store: store, links: links, authorization: authorization, controlEnvironment: controlEnvironment, auditRecorder: auditRecorder, secretResolver: secretResolver
    ) : nil
    if let lifecycle {
      let images = DaemonClusterWorkerImagePull(store: store, links: links, audit: auditRecorder)
      environment.pullClusterImage = { options, worker, caller in
        try await images.run(options, worker: worker, subject: caller.actor.identifier,
          authorize: authorization.imagePullFence(options, worker: worker, caller: caller))
      }
      environment.clusterNodeRoster = ClusterNodeRepository(store: store)
      environment.runClusterCleanup = { request, caller in
        try await lifecycle.runCleanup(request, caller: caller)
      }
      environment.runClusterLifecycle = { options, manifest, subject, caller in
        try await lifecycle.run(options, text: manifest, subject: subject, caller: caller)
      }
      let removals = ClusterWorkerRemovalRepository(store: store)
      environment.clusterWorkerEvents = { options, caller in
        let authorize = try authorization.workerEventsFence(options, caller: caller)
        try authorize()
        let page = try ClusterRemoteEventRepository(store: store).retainedPage(node: options.node, after: options.cursor, pageSize: options.limit)
        try authorize()
        return page
      }
      if let auditRecorder {
        let logs = DaemonClusterReplicaLogs(store: store, links: links, authorization: authorization, audit: auditRecorder,
                                            controlRuntime: baseEnvironment.runtimeAdapterForProvider)
        environment.clusterReplicaLogScope = { try logs.scope($0) }
        environment.readClusterReplicaLogs = { try await logs.read($0, caller: $1) }
        environment.clusterReplicaExecScope = { try logs.scope($0) }
        environment.executeClusterReplica = { try await logs.execute($0, caller: $1) }
      }
      let status = DaemonClusterProjectStatus(store: store, links: links, auditRecorder: auditRecorder,
                                              controlRuntime: baseEnvironment.runtimeAdapterForProvider)
      environment.clusterProjectStatus = { options, caller in
        let authorize = try authorization.projectStatusFence(options, caller: caller)
        return try await status.run(options, subject: caller.actor.identifier, authorize: authorize)
      }
      let replacement = DaemonClusterAutomaticReplacement(store: store, links: links, auditRecorder: auditRecorder,
          controlEnvironment: controlEnvironment)
      environment.clusterReplacementStatus = { project, source, output in
        try replacement.status(project: project, source: source, output: output)
      }
      environment.clusterAutoReplacementPolicy = { options, caller in
        try authorization.autoReplacementPolicy(options, caller: caller)
      }
      let drain = DaemonClusterDrainAdmission(store: store, links: links, auditRecorder: auditRecorder,
          controlEnvironment: controlEnvironment)
      environment.previewClusterDrain = { project, node, output, caller in
        try await drain.preview(project: project, node: node, output: output, subject: caller?.actor.identifier)
      }
      environment.confirmClusterDrain = { project, node, digest, output, caller in
        let operatorFence = try authorization.drainFence(project: project, node: node, digest: digest, caller: caller)
        return try await drain.confirm(project: project, node: node, digest: digest, output: output, operatorFence: operatorFence)
      }
      environment.clusterWorkerRemovals = removals
      let invitations = ClusterEnrollmentRepository(store: store)
      environment.rejoinWorkerUUID = { try invitations.workerUUID(named: $0) }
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
      environment.clusterRecoveryStatus = ClusterRestoreRecoveryStatusRepository(store: store)
      let recovery = DaemonClusterRecoveryChanges(store: store, enrollment: enrollment)
      environment.clusterRecoveryChange = { try recovery.apply($0) }
      let removalDelivery = DaemonClusterRemovalDelivery(store: store, links: links, enrollment: enrollment, auditRecorder: auditRecorder)
      environment.revokeClusterWorker = { node, authority, operation in
        try Task.checkCancellation()
        let (intent, link) = try links.revoke(node, authority: authority, operation: operation, repository: removals)
        try? await removalDelivery.deliver(intent, on: link)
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
    return (enrollmentAuthority, lifecycle)
  }

  static func clusterHeartbeats(
    store: SQLiteStateStore, control: ClusterEnrollmentAuthority?, worker: DaemonClusterEnrollment.Worker?,
    links: DaemonClusterControlLinks, lifecycle: DaemonClusterLifecycleCommand?, environment: CLIEnvironment, keychain: SecKeychain?,
    auditRecorder: any ControlSecurityAuditRecording
  ) -> Task<Void, Never>? {
    if let control {
      let rotation = keychain.map { ClusterControlCertificateRotation(store: store, keychain: $0) }
        ?? ClusterControlCertificateRotation(store: store)
      return Task {
        await withTaskGroup(of: Void.self) { tasks in
          tasks.addTask { await DaemonClusterEnrollment.poll(control, auditRecorder: auditRecorder) }
          if let lifecycle { tasks.addTask { await lifecycle.runRecovery() } }
          if let lifecycle { tasks.addTask { await lifecycle.runGatewayDNS() } }
          tasks.addTask {
            await DaemonClusterGatewayReadiness(store: store, links: links, auditRecorder: auditRecorder,
              controlRuntime: environment.runtimeAdapterForProvider).run()
          }
          tasks.addTask { await DaemonClusterRemoteEvents(store: store, links: links, auditRecorder: auditRecorder).run() }
          tasks.addTask { await DaemonClusterRemovalDelivery(store: store, links: links, enrollment: control, auditRecorder: auditRecorder).run() }
          if let installation = store.configuration.localPathResolution, let executable = Bundle.main.executableURL {
            let gateway = DaemonClusterControlGateway(store: store,
                services: .init(store: store, links: links, auditRecorder: auditRecorder))
            tasks.addTask { await gateway.run(installation: installation, executable: executable) }
          }
          tasks.addTask {
            await DaemonClusterAutomaticReplacement(store: store, links: links, auditRecorder: auditRecorder,
                controlEnvironment: lifecycle?.controlEnvironment).run()
          }
          tasks.addTask {
            await DaemonClusterHeartbeats.control(store: store, enrollment: control, links: links, rotationAuthority: rotation,
                                                 auditRecorder: auditRecorder, runtime: environment.runtimeAdapterForProvider)
          }
          await tasks.waitForAll()
        }
      }
    }
    guard let worker, let reset = environment.clusterWorkerReset else { return nil }
    let removal = ClusterWorkerRemovalHandler(reset: reset, runtime: environment.runtimeAdapterForProvider)
    let rotation = ClusterWorkerCertificateRotation(store: store, keychain: keychain)
    let gateway = DaemonClusterWorkerGateway(store: store, auditRecorder: auditRecorder)
    return Task {
      await withTaskGroup(of: Void.self) { tasks in
        tasks.addTask {
          await DaemonClusterHeartbeats.worker(store: store, enrollment: worker, removal: removal, rotation: rotation,
                                               environment: environment, auditRecorder: auditRecorder, gateway: gateway)
        }
        #if HOSTWRIGHT_TEST_RUNTIME
        if environment.clusterWorkerResetRuntimeMode.allowsRecordingInventory,
           let runtime = try? environment.runtimeAdapterForProvider(.appleContainerCLI) as? HostwrightTestRecordingRuntime,
           let outbound = runtime.outbound {
          tasks.addTask { await outbound.run(gateway) }
        }
        #endif
        tasks.addTask { await gateway.run() }
        tasks.addTask { await gateway.runDNSRefresh(environment: environment) }
        tasks.addTask {
          await DaemonWorkerLifecycleExecution(store: store, environment: environment)
            .runRecovery(removal: removal, rotation: rotation, auditRecorder: auditRecorder)
        }
        await tasks.waitForAll()
      }
    }
  }
}
