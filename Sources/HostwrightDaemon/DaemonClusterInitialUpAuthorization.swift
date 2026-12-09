import Foundation
import HostwrightCLI
import HostwrightCommandTransport
import HostwrightControlPlane
import HostwrightCore
import HostwrightPolicy
import HostwrightRuntime
import HostwrightState

struct DaemonClusterInitialUpAuthorization: Sendable {
    typealias OperatorFence = (subject: String, generation: Int, validate: @Sendable () throws -> Void)

    let store: SQLiteStateStore
    let rbac: RBACAuthorizationEngine
    let admission: AdmissionPolicyEngine

    func capture(
        _ caller: ClusterLifecycleCaller?, subject: String, project: UUID, digest: String,
        timeoutSeconds: Int, parallelism: Int, command: LifecycleCommandKind = .up, runtimeProvider: RuntimeProviderSelection = .automatic
    ) throws -> ClusterInitialUpJournal.RecoveryAuthorization {
        guard let caller, caller.actor.identifier == subject else { throw Self.denied }
        let now = Date()
        let identity = try activeIdentity(subject, now: now)
        guard identity.userID == caller.actor.userID, identity.credentialID == caller.actor.credentialID,
              identity.codeIdentity.codeDirectoryHash == caller.actor.codeIdentityHash else { throw Self.denied }
        let request = ControlRequestEnvelope(
            apiVersion: caller.request.apiVersion, protocolRevision: caller.request.protocolRevision,
            requestID: caller.request.requestID, operation: caller.request.operation,
            timeoutMilliseconds: caller.request.timeoutMilliseconds, body: caller.request.body
        )
        guard try ControlPlaneCanonicalJSON.encode(request).count <= 12_288 else { throw Self.denied }
        let saved = ClusterInitialUpJournal.RecoveryAuthorization(request: request, identityGeneration: identity.generation)
        _ = try require(saved, identity: identity, project: project, digest: digest,
                        timeoutSeconds: timeoutSeconds, parallelism: parallelism, now: now, command: command, runtimeProvider: runtimeProvider)
        return saved
    }

    func requireTeardown(
        _ saved: ClusterInitialUpJournal.RecoveryAuthorization, subject: String, project: UUID, digest: String,
        timeoutSeconds: Int, parallelism: Int, command: LifecycleCommandKind
    ) throws {
        let now = Date()
        _ = try require(saved, identity: activeIdentity(subject, now: now), project: project, digest: digest,
                        timeoutSeconds: timeoutSeconds, parallelism: parallelism, now: now, command: command)
    }

    func require(_ entry: ClusterInitialUpJournal.Entry) throws -> LifecycleCLIOptions {
        guard let saved = entry.options.recoveryAuthorization else { throw Self.denied }
        let now = Date()
        return try require(saved, identity: activeIdentity(entry.options.subject, now: now), project: entry.projectUUID,
                           digest: entry.planSHA256, timeoutSeconds: entry.options.timeoutSeconds,
                           parallelism: entry.options.parallelism, now: now, runtimeProvider: entry.options.runtimeProvider ?? .automatic)
    }

    private func require(
        _ saved: ClusterInitialUpJournal.RecoveryAuthorization, identity: ControlPeerIdentityRecord, project: UUID,
        digest: String, timeoutSeconds: Int, parallelism: Int, now: Date, command: LifecycleCommandKind = .up,
        runtimeProvider: RuntimeProviderSelection = .automatic
    ) throws -> LifecycleCLIOptions {
        let request = saved.request
        try request.validate()
        let projectID = project.uuidString.lowercased()
        guard saved.identityGeneration == identity.generation, request.idempotencyKey == nil, request.operation == command.rawValue,
              let route = try CLIControlRoute.validate(request: request), route.mutating,
              route.authorizationScope.projectIdentifier == projectID, route.authorizationScope.resourceIdentifier == nil,
              case .lifecycle(let options) = try CLICommand.parse(arguments: route.arguments),
              options.command == command, options.cluster, !options.dryRun, options.confirmationPlanSHA256 == digest,
              options.serviceNames.isEmpty, options.stateDatabasePath == nil, options.runtimeProvider == runtimeProvider,
              options.workloadProfileID == nil, options.workloadProfileSHA256 == nil,
              options.timeoutSeconds == timeoutSeconds, options.parallelism == parallelism else { throw Self.denied }
        let subject = LocalSubject(identifier: identity.subjectID, userID: identity.userID,
                                   codeIdentityHash: identity.codeIdentity.codeDirectoryHash, credentialID: identity.credentialID)
        let decision = try rbac.authorize(subject: subject, request: request, authoritativeProjectIdentifier: projectID,
                                          authoritativeResourceIdentifier: nil, at: now)
        let policy = try admission.evaluate(subjectID: subject.identifier, request: request, at: now)
        guard decision.effect == .allow, policy.allowed, !policy.dryRun, policy.effectiveRequest == request else { throw Self.denied }
        return options
    }

    func imagePullFence(
        _ options: ImageCLIOptions, worker: UUID, caller: ClusterLifecycleCaller
    ) throws -> @Sendable () throws -> Void {
        let denial = HostwrightDiagnostic(code: .daemonDenied, message: "Node image pulls require current authorization for the exact worker.")
        guard let route = try CLIControlRoute.validate(request: caller.request), route.operation == "cluster.image.pull",
              case .image(let scoped) = try CLICommand.parse(arguments: route.arguments), scoped == options,
              scoped.clusterNodeIdentifier != nil else { throw denial }
        return try liveFence(caller, route: route, mutating: true, project: nil, resource: worker, denial: denial).validate
    }

    func rollingUpdateFence(
        _ options: LifecycleCLIOptions, project: UUID, caller: ClusterLifecycleCaller?
    ) throws -> OperatorFence {
        let denial = HostwrightDiagnostic(code: .daemonDenied, message: "Cluster update requires access to the exact project.")
        guard let caller, let route = try CLIControlRoute.validate(request: caller.request), route.operation == "update",
              case .lifecycle(let scoped) = try CLICommand.parse(arguments: route.arguments),
              scoped.command == .update, scoped.cluster, scoped.dryRun == options.dryRun,
              scoped.confirmationPlanSHA256 == options.confirmationPlanSHA256,
              scoped.timeoutSeconds == options.timeoutSeconds, scoped.parallelism == options.parallelism else { throw denial }
        return try liveFence(caller, route: route, mutating: !options.dryRun, project: project, resource: nil, denial: denial)
    }

    func stopFence(
        _ options: LifecycleCLIOptions, project: UUID, caller: ClusterLifecycleCaller?
    ) throws -> OperatorFence {
        try retainedLifecycleFence(options, command: .stop, project: project, caller: caller)
    }

    func startFence(_ options: LifecycleCLIOptions, project: UUID, caller: ClusterLifecycleCaller?) throws -> OperatorFence {
        try retainedLifecycleFence(options, command: .start, project: project, caller: caller)
    }

    func restartFence(_ options: LifecycleCLIOptions, project: UUID, caller: ClusterLifecycleCaller?) throws -> OperatorFence {
        try retainedLifecycleFence(options, command: .restart, project: project, caller: caller)
    }

    func runFence(_ options: LifecycleCLIOptions, project: UUID, caller: ClusterLifecycleCaller?) throws -> OperatorFence {
        try retainedLifecycleFence(options, command: .run, project: project, caller: caller)
    }

    func scaleDownFence(_ options: LifecycleCLIOptions, project: UUID, caller: ClusterLifecycleCaller?) throws -> OperatorFence {
        let denial = HostwrightDiagnostic(code: .daemonDenied, message: "Cluster scale-down requires current access to the exact project.")
        guard let caller, let route = try CLIControlRoute.validate(request: caller.request), route.operation == "up",
              case .lifecycle(let scoped) = try CLICommand.parse(arguments: route.arguments), scoped == options else { throw denial }
        let up = try liveFence(caller, route: route, mutating: true, project: project, resource: nil, denial: denial)
        let confirmation = options.confirmationPlanSHA256.map { ["--confirm-plan", $0] } ?? ["--dry-run"]
        let removalRoute = try CLIControlRoute.classify(arguments: ["rm", options.manifestPath, "--cluster"] + confirmation)
            .withAuthorizationScope(.init(projectIdentifier: project.uuidString.lowercased(), resourceIdentifier: nil))
        let removalRequest = ControlRequestEnvelope(apiVersion: caller.request.apiVersion, protocolRevision: caller.request.protocolRevision,
            requestID: caller.request.requestID, operation: removalRoute.operation, timeoutMilliseconds: caller.request.timeoutMilliseconds,
            body: removalRoute.requestBody())
        let removal = try liveFence(.init(request: removalRequest, actor: caller.actor), route: removalRoute, mutating: !options.dryRun,
                                    project: project, resource: nil, denial: denial)
        return (up.subject, up.generation, {
            try up.validate()
            try removal.validate()
        })
    }

    private func retainedLifecycleFence(
        _ options: LifecycleCLIOptions, command: LifecycleCommandKind, project: UUID, caller: ClusterLifecycleCaller?
    ) throws -> OperatorFence {
        let denial = HostwrightDiagnostic(code: .daemonDenied, message: "Cluster \(command.rawValue) requires access to the exact project.")
        guard let caller, let route = try CLIControlRoute.validate(request: caller.request), route.operation == command.rawValue,
              case .lifecycle(let scoped) = try CLICommand.parse(arguments: route.arguments), scoped == options else { throw denial }
        return try liveFence(caller, route: route, mutating: !options.dryRun, project: project, resource: nil, denial: denial)
    }

    func removalFence(
        _ options: LifecycleCLIOptions, project: UUID, caller: ClusterLifecycleCaller?
    ) throws -> OperatorFence {
        let denial = HostwrightDiagnostic(code: .daemonDenied, message: "Cluster rm requires access to the exact project.")
        guard let caller, let route = try CLIControlRoute.validate(request: caller.request), route.operation == "rm",
              case .lifecycle(let scoped) = try CLICommand.parse(arguments: route.arguments), scoped == options else { throw denial }
        return try liveFence(caller, route: route, mutating: !options.dryRun, project: project, resource: nil, denial: denial)
    }

    func cleanupFence(_ input: ClusterCleanupRequest, project: UUID, caller: ClusterLifecycleCaller) throws -> OperatorFence {
        let denial = HostwrightDiagnostic(code: .daemonDenied, message: "Cluster cleanup requires access to the exact project.")
        guard let route = try CLIControlRoute.validate(request: caller.request), route.operation == "cleanup",
              case .cleanup(let path, let state, let confirmation, let profile, let approval) = try CLICommand.parse(arguments: route.arguments),
              path == input.manifestPath, state == nil, confirmation == input.confirmation, profile == nil, approval == nil else {
            throw denial
        }
        return try liveFence(caller, route: route, mutating: true, project: project, resource: nil, denial: denial)
    }

    func drainFence(
        project: UUID, node: UUID, digest: String, caller: ClusterLifecycleCaller
    ) throws -> OperatorFence {
        let denial = HostwrightDiagnostic(code: .daemonDenied, message: "Drain requires current authorization for the exact worker and project.")
        guard let route = try CLIControlRoute.validate(request: caller.request), route.operation == "node.drain",
              case .nodeDrainPreview(let options) = try CLICommand.parse(arguments: route.arguments),
              options.confirmation == digest, options.projectUUID == project else { throw denial }
        return try liveFence(caller, route: route, mutating: true, project: project, resource: node, denial: denial)
    }

    func replicaLogsFence(
        _ options: ClusterReplicaLogOptions, project: UUID, placement: UUID, caller: ClusterLifecycleCaller
    ) throws -> @Sendable () throws -> Void {
        let denial = HostwrightDiagnostic(code: .daemonDenied, message: "Replica logs require current access to the exact project and placement.")
        guard let route = try CLIControlRoute.validate(request: caller.request), route.operation == ClusterReplicaLogOptions.operation,
              case .clusterReplicaLogs(let scoped) = try CLICommand.parse(arguments: route.arguments), scoped == options else { throw denial }
        return try liveFence(caller, route: route, mutating: false, project: project, resource: placement, denial: denial).validate
    }

    func replicaExecFence(
        _ options: ClusterReplicaExecOptions, project: UUID, placement: UUID, caller: ClusterLifecycleCaller
    ) throws -> @Sendable () throws -> Void {
        let denial = HostwrightDiagnostic(code: .daemonDenied, message: "Replica exec requires execute permission on the exact project and placement.")
        guard let route = try CLIControlRoute.validate(request: caller.request), route.operation == ClusterReplicaExecOptions.operation,
              case .clusterReplicaExec(let scoped) = try CLICommand.parse(arguments: route.arguments), scoped == options else { throw denial }
        return try liveFence(caller, route: route, mutating: true, project: project, resource: placement, denial: denial).validate
    }

    func projectStatusFence(_ options: ClusterProjectStatusOptions, caller: ClusterLifecycleCaller) throws -> @Sendable () throws -> Void {
        let denial = HostwrightDiagnostic(code: .daemonDenied, message: "Cluster project status requires current access to the exact project.")
        guard let route = try CLIControlRoute.validate(request: caller.request), route.operation == ClusterProjectStatusOptions.operation,
              case .clusterProjectStatus(let scoped) = try CLICommand.parse(arguments: route.arguments), scoped == options else { throw denial }
        return try liveFence(caller, route: route, mutating: false, project: options.project, resource: nil, denial: denial).validate
    }

    func workerEventsFence(_ options: ClusterWorkerEventsOptions, caller: ClusterLifecycleCaller) throws -> @Sendable () throws -> Void {
        let denial = HostwrightDiagnostic(code: .daemonDenied, message: "Worker events require current access to the exact worker.")
        guard let route = try CLIControlRoute.validate(request: caller.request), route.operation == ClusterWorkerEventsOptions.operation,
              case .clusterWorkerEvents(let scoped) = try CLICommand.parse(arguments: route.arguments), scoped == options else { throw denial }
        return try liveFence(caller, route: route, mutating: false, project: nil, resource: options.node, denial: denial).validate
    }

    func autoReplacementPolicy(
        _ options: ClusterAutoReplacementPolicyOptions, caller: ClusterLifecycleCaller
    ) throws -> Bool {
        let denial = HostwrightDiagnostic(code: .daemonDenied, message: "Automatic replacement policy requires a current cluster administrator.")
        guard let route = try CLIControlRoute.validate(request: caller.request),
              route.operation == ClusterAutoReplacementPolicyOptions.operation,
              case .clusterAutoReplacementPolicy(let scoped) = try CLICommand.parse(arguments: route.arguments),
              scoped == options,
              let authority = try ClusterWorkerRemovalRepository(store: store).controlAuthority() else { throw denial }
        let fence = try liveFence(caller, route: route, mutating: options.requestedEnabled != nil,
                                  project: nil, resource: nil, denial: denial)
        try fence.validate()
        let policy = ClusterAutoReplacementPolicy(store: store)
        do {
            guard let enabled = options.requestedEnabled else { return try policy.enabled(authority: authority) }
            try policy.setEnabled(enabled, authority: authority, subject: fence.subject, generation: fence.generation)
            return enabled
        } catch ClusterAssignmentStateError.invalidAuthority {
            throw denial
        }
    }

    private func liveFence(
        _ caller: ClusterLifecycleCaller, route: CLIControlRoute, mutating: Bool, project: UUID?, resource: UUID?,
        denial: HostwrightDiagnostic
    ) throws -> OperatorFence {
        let projectID = project?.uuidString.lowercased()
        let resourceID = resource?.uuidString.lowercased()
        guard route.mutating == mutating, route.authorizationScope.projectIdentifier == projectID,
              route.authorizationScope.resourceIdentifier == resourceID,
              let initial = try? activeIdentity(caller.actor.identifier, now: Date()) else { throw denial }
        let validate: @Sendable () throws -> Void = {
            let now = Date()
            guard let current = try? activeIdentity(caller.actor.identifier, now: now), current.generation == initial.generation,
                  current.userID == caller.actor.userID, current.credentialID == caller.actor.credentialID,
                  current.codeIdentity.codeDirectoryHash == caller.actor.codeIdentityHash else { throw denial }
            let decision = try rbac.authorize(
                subject: caller.actor, request: caller.request, authoritativeProjectIdentifier: projectID,
                authoritativeResourceIdentifier: resourceID, at: now
            )
            let policy = try admission.evaluate(subjectID: caller.actor.identifier, request: caller.request, at: now)
            guard decision.effect == .allow, policy.allowed, !policy.dryRun, policy.effectiveRequest == caller.request else { throw denial }
        }
        return (initial.subjectID, initial.generation, validate)
    }

    private func activeIdentity(_ subject: String, now: Date) throws -> ControlPeerIdentityRecord {
        guard let identity = try store.controlIdentities.loadIdentity(subject), identity.revokedAt == nil else { throw Self.denied }
        if let expires = identity.credentialExpiresAt {
            guard let expiration = ISO8601DateFormatter().date(from: expires), expiration > now else { throw Self.denied }
        }
        return identity
    }

    private static var denied: HostwrightDiagnostic {
        HostwrightDiagnostic(code: .daemonDenied, message: "Cluster lifecycle execution requires current authorization for the confirmed project.")
    }
}
