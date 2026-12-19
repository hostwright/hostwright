import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightControlPlane
import HostwrightCore
import HostwrightObservability
import HostwrightReconciler
import HostwrightRuntime
import HostwrightState
import Network

enum DaemonClusterHeartbeats {
    private static let batchSize = 8
    private static let interval = Duration.seconds(2)
    private static let handshakeTimeout = Duration.seconds(3)
    private static let exchangeTimeout = Duration.seconds(5)
    static func control(
        store: SQLiteStateStore, enrollment: ClusterEnrollmentAuthority, links: DaemonClusterControlLinks,
        rotationAuthority: ClusterControlCertificateRotation, auditRecorder: any ControlSecurityAuditRecording,
        runtime: @escaping @Sendable (RuntimeProviderID) throws -> any RuntimeAdapter
    ) async {
        let authorityRepository = ClusterWorkerRemovalRepository(store: store)
        let endpoints = ClusterWorkerEndpointRepository(store: store)
        let roster = ClusterNodeRepository(store: store)
        let restoreInventory = DaemonClusterRestoreInventory(store: store, auditRecorder: auditRecorder)
        let events = store.events
        let serviceRelay = DaemonClusterServiceRelay(store: store, links: links, auditRecorder: auditRecorder, controlRuntime: runtime)
        let rotation = DaemonClusterCertificateRotation(
            authority: rotationAuthority, repository: ClusterCertificateRotationRepository(store: store), auditRecorder: auditRecorder
        )
        let clock = ContinuousClock()
        var inventoryCursor: UUID?
        defer { links.discardAbsent([]) }
        var recordedObservationStart = false
        while !Task.isCancelled {
            let nextTick = clock.now + interval
            if !recordedObservationStart {
                recordedObservationStart = (try? events.recordClusterLinkObservationStart()) != nil
            }
            do {
                if let authority = try authorityRepository.controlAuthority() {
                    inventoryCursor = nil
                    try await sweep(authority: authority, enrollment: enrollment, endpoints: endpoints,
                                    authorityRepository: authorityRepository, roster: roster, links: links, rotation: rotation, events: events, serviceRelay: serviceRelay)
                } else {
                    links.discardAbsent([])
                    inventoryCursor = try await restoreInventory.sweep(after: inventoryCursor) {
                        try enrollment.restoreInventoryTransportMaterial(for: $0)
                    }
                }
            } catch {
                links.discardAbsent([])
            }
            do { try await clock.sleep(until: nextTick) }
            catch { return }
        }
    }

    private static func sweep(
        authority: ClusterWorkerRemovalAuthority, enrollment: ClusterEnrollmentAuthority,
        endpoints: ClusterWorkerEndpointRepository, authorityRepository: ClusterWorkerRemovalRepository,
        roster: ClusterNodeRepository, links: DaemonClusterControlLinks, rotation: DaemonClusterCertificateRotation,
        events: EventLedger, serviceRelay: DaemonClusterServiceRelay
    ) async throws {
        var seen = Set<UUID>()
        defer { links.discardAbsent(seen) }
        var targets = try endpoints.activeEndpoints(
            generation: authority.authorityGeneration, after: nil, limit: batchSize, now: Date()
        )
        while !Task.isCancelled && !targets.isEmpty {
            await withDiscardingTaskGroup { group in
                for target in targets {
                    seen.insert(target.nodeUUID)
                    group.addTask {
                        try? await poll(
                            target, authority: authority, enrollment: enrollment,
                            authorityRepository: authorityRepository, roster: roster, links: links, rotation: rotation, events: events, serviceRelay: serviceRelay
                        )
                    }
                }
            }
            guard targets.count == batchSize, let last = targets.last else { return }
            targets = try endpoints.activeEndpoints(
                generation: authority.authorityGeneration, after: last.nodeUUID, limit: batchSize, now: Date()
            )
        }
    }

    private static func poll(
        _ target: ClusterWorkerEndpointRepository.Endpoint, authority: ClusterWorkerRemovalAuthority,
        enrollment: ClusterEnrollmentAuthority, authorityRepository: ClusterWorkerRemovalRepository,
        roster: ClusterNodeRepository, links: DaemonClusterControlLinks, rotation: DaemonClusterCertificateRotation,
        events: EventLedger, serviceRelay: DaemonClusterServiceRelay
    ) async throws {
        let previous = links.link(for: target.nodeUUID)
        let candidate = try? rotation.candidate(for: target.nodeUUID)
        if let candidate, !candidate.committed,
           await confirmRotation(candidate, target: target, authority: authority, enrollment: enrollment,
                                 previous: previous, links: links, rotation: rotation) { return }
        let worker: DaemonClusterControlLinks.Link
        let measuredOnConnect: Bool
        do {
            if let previous, previous.target == target, previous.authority == authority {
                try authorityRepository.requireActiveWorker(
                    target.nodeUUID, authority: authority, presentedLeaf: .server(target.serverSHA256)
                )
                worker = previous
                measuredOnConnect = false
            } else {
                worker = try await establish(
                    target, authority: authority, enrollment: enrollment, repository: authorityRepository, links: links,
                    roster: roster, events: events, serviceRelay: serviceRelay
                )
                measuredOnConnect = true
            }
        } catch {
            if let previous { links.discard(previous) }
            if let candidate, candidate.committed {
                _ = await confirmRotation(candidate, target: target, authority: authority, enrollment: enrollment,
                                          previous: nil, links: links, rotation: rotation)
            }
            throw error
        }
        do {
            if !measuredOnConnect {
                _ = try await receiveHeartbeat(worker, roster: roster, links: links, events: events, timeout: exchangeTimeout)
            }
        } catch {
            links.discard(worker)
            throw error
        }
        try? await rotation.requestIfDue(on: worker.session)
    }

    // Heartbeats share the worker's state writer with lifecycle execution. Allow a short
    // write to finish without losing the session that owns an in-flight assignment.
    static func sampleWorkerCapacity(
        store: SQLiteStateStore, measure: () throws -> ClusterNodeCapacityReport
    ) throws -> ClusterNodeCapacityReport {
        try StateUpgradeService(store: store).withBoundedStateAccessWait(lockWaitMilliseconds: 1_000) {
            try Task.checkCancellation()
            do {
                return try measure()
            } catch SchedulerPressureAuthorityError.staleGeneration {
                // A concurrent admission can advance pressure after the sampler reads it.
                // Measure again once, including the new generation and observation time.
                try Task.checkCancellation()
                return try measure()
            }
        }
    }

    static func receiveHeartbeat(
        _ worker: DaemonClusterControlLinks.Link, roster: ClusterNodeRepository, links: DaemonClusterControlLinks,
        events: EventLedger, timeout: Duration, sampleAt: ContinuousClock.Instant? = nil
    ) async throws -> ClusterNodeCapacityReport {
        let observation = try await worker.session.readMeasuredCompatibleCapacity(timeout: timeout)
        try recordCurrentHeartbeat(observation, from: worker, roster: roster, links: links, events: events, sampleAt: sampleAt)
        return observation.report
    }

    static func recordCurrentHeartbeat(
        _ observation: ClusterEnrolledHeartbeat.ControlSession.CapacityObservation, from worker: DaemonClusterControlLinks.Link,
        roster: ClusterNodeRepository, links: DaemonClusterControlLinks, events: EventLedger,
        sampleAt: ContinuousClock.Instant? = nil
    ) throws {
        let recorded = try links.recordIfCurrent(worker) {
            try Task.checkCancellation()
            try acceptReport(observation.report, from: worker, roster: roster)
            publishHeartbeat(worker.session.sampleAcceptedHeartbeat(observation, at: sampleAt), from: worker, events: events)
        }
        guard recorded else { throw ClusterEnrolledLinkError.unauthorizedPeer }
    }

    static func registerMeasuredLink(
        _ worker: DaemonClusterControlLinks.Link, repository: ClusterWorkerRemovalRepository,
        roster: ClusterNodeRepository, links: DaemonClusterControlLinks, events: EventLedger, timeout: Duration,
        sampleAt: ContinuousClock.Instant? = nil
    ) async throws -> ClusterNodeCapacityReport {
        let observation = try await worker.session.readMeasuredCompatibleCapacity(timeout: timeout)
        var initialSample: ClusterEnrolledHeartbeat.ControlSession.HeartbeatSample?
        try links.register(worker, repository: repository) {
            try acceptReport(observation.report, from: worker, roster: roster)
            initialSample = worker.session.sampleAcceptedHeartbeat(observation, at: sampleAt)
        }
        guard links.recordIfCurrent(worker, {
            publishHeartbeat(initialSample, from: worker, events: events)
        }) else { throw ClusterEnrolledLinkError.unauthorizedPeer }
        return observation.report
    }

    private static func acceptReport(
        _ report: ClusterNodeCapacityReport, from worker: DaemonClusterControlLinks.Link, roster: ClusterNodeRepository
    ) throws {
        let authority = worker.authority
        try roster.recordWorkerReport(report, authenticatedWorker: .init(
            clusterUUID: authority.clusterUUID, nodeUUID: worker.target.nodeUUID, certificateGeneration: authority.authorityGeneration,
            authoritySHA256: worker.session.worker.authorityCertificateSHA256,
            presentedLeaf: .server(worker.session.worker.certificateSHA256)
        ), authority: authority, clusterOperationUUID: worker.session.clusterOperationUUID)
    }

    private static func publishHeartbeat(
        _ sample: ClusterEnrolledHeartbeat.ControlSession.HeartbeatSample?, from worker: DaemonClusterControlLinks.Link, events: EventLedger
    ) {
        guard let sample else { return }
        let measurement = ClusterLinkMeasurement(
            roundTripMilliseconds: sample.roundTripMilliseconds, bytesTransferred: sample.bytesTransferred,
            openStreams: sample.openStreams, heartbeatAgeMilliseconds: sample.heartbeatAgeMilliseconds
        )
        if (try? events.appendClusterEvent(
            .linkHeartbeat, operation: .init(clusterOperationUUID: worker.session.clusterOperationUUID),
            nodeUUID: worker.target.nodeUUID, link: measurement
        )) != nil {
            worker.session.recordPublishedHeartbeatSample(sample)
        }
    }

    private static func confirmRotation(
        _ candidate: ClusterCertificateRotationRepository.ControlRotationCandidate,
        target: ClusterWorkerEndpointRepository.Endpoint, authority: ClusterWorkerRemovalAuthority,
        enrollment: ClusterEnrollmentAuthority, previous: DaemonClusterControlLinks.Link?,
        links: DaemonClusterControlLinks, rotation: DaemonClusterCertificateRotation
    ) async -> Bool {
        do {
            try await rotation.confirm(candidate, at: target, control: authority, enrollment: enrollment) {
                if let previous { links.discard(previous) }
            }
            return true
        } catch {
            return false
        }
    }

    private static func establish(
        _ target: ClusterWorkerEndpointRepository.Endpoint, authority: ClusterWorkerRemovalAuthority,
        enrollment: ClusterEnrollmentAuthority, repository: ClusterWorkerRemovalRepository, links: DaemonClusterControlLinks,
        roster: ClusterNodeRepository, events: EventLedger, serviceRelay: DaemonClusterServiceRelay
    ) async throws -> DaemonClusterControlLinks.Link {
        let session = try await connect(target, authority: authority, enrollment: enrollment, authorityRepository: repository)
        let entry = DaemonClusterControlLinks.Link(target: target, authority: authority, session: session, events: events)
        do {
            _ = try await registerMeasuredLink(entry, repository: repository, roster: roster, links: links,
                                               events: events, timeout: exchangeTimeout)
            session.receiveServiceRelays { stream in try await serviceRelay.serve(stream, from: entry) }
            return entry
        } catch {
            session.cancel()
            throw error
        }
    }

    static func connect(
        _ target: ClusterWorkerEndpointRepository.Endpoint, authority: ClusterWorkerRemovalAuthority,
        enrollment: ClusterEnrollmentAuthority, authorityRepository: ClusterWorkerRemovalRepository
    ) async throws -> ClusterEnrolledHeartbeat.ControlSession {
        let presentedLeaf = ClusterWorkerRemovalRepository.PresentedLeaf.server(target.serverSHA256)
        try authorityRepository.requireActiveWorker(target.nodeUUID, authority: authority, presentedLeaf: presentedLeaf)
        guard let epoch = UInt64(exactly: authority.membershipEpoch) else { throw ClusterEnrolledLinkError.unauthorizedPeer }
        let (link, identity) = try await connectPinned(target, authority: authority, enrollment: enrollment)
        do {
            try authorityRepository.requireActiveWorker(target.nodeUUID, authority: authority, presentedLeaf: presentedLeaf)
            return try await ClusterEnrolledHeartbeat.establishControl(
                on: link, controlIdentity: identity, membershipEpoch: ClusterMembershipEpoch(epoch), timeout: exchangeTimeout
            )
        } catch {
            link.cancel()
            throw error
        }
    }

    static func connectPinned(
        _ target: ClusterWorkerEndpointRepository.Endpoint, authority: ClusterWorkerRemovalAuthority,
        enrollment: ClusterEnrollmentAuthority
    ) async throws -> (ClusterQUICLink, ClusterNodeAgentTransportIdentity) {
        let (identity, trust) = try enrollment.controlTransportMaterial(for: authority)
        return try await connectPinned(target, authority: authority, identity: identity, trust: trust)
    }

    static func connectPinned(
        _ target: ClusterWorkerEndpointRepository.Endpoint, authority: ClusterWorkerRemovalAuthority,
        identity: ClusterCertificateIdentityHandle, trust: ClusterCertificateTrustBundle
    ) async throws -> (ClusterQUICLink, ClusterNodeAgentTransportIdentity) {
        guard let generation = UInt64(exactly: authority.authorityGeneration),
              trust.authorities.contains(where: { $0.generation.value == generation && $0.certificateSHA256 == authority.authoritySHA256 })
        else { throw ClusterEnrolledLinkError.unauthorizedPeer }
        let address = try ClusterEnrollmentAddress(target.address)
        let adapter = try ClusterNodeAgentTransportSecurityAdapter(
            side: .client, clusterID: ClusterID(uuid: authority.clusterUUID),
            localNodeID: ClusterNodeID(uuid: authority.controlNodeUUID), peerNodeID: ClusterNodeID(uuid: target.nodeUUID),
            peerGeneration: ClusterCertificateGeneration(generation), localIdentity: identity, trustBundle: trust,
            nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds()
        )
        let link = try await ClusterQUICLink.connect(
            host: NWEndpoint.Host(address.host), port: address.port, adapter: adapter, handshakeTimeout: handshakeTimeout
        )
        guard case .server(let peer) = link.authenticatedPeer, peer.certificateSHA256 == target.serverSHA256,
              peer.authorityCertificateSHA256 == authority.authoritySHA256 else {
            link.cancel()
            throw ClusterEnrolledLinkError.unauthorizedPeer
        }
        return (link, adapter.localIdentity)
    }

    static func worker(
        store: SQLiteStateStore, enrollment: DaemonClusterEnrollment.Worker, removal: ClusterWorkerRemovalHandler,
        rotation: ClusterWorkerCertificateRotation, environment: CLIEnvironment, auditRecorder: any ControlSecurityAuditRecording,
        gateway: DaemonClusterWorkerGateway
    ) async {
        let planning = ClusterWorkerLifecyclePlanning(environment: environment)
        let execution = DaemonWorkerLifecycleExecution(store: store, environment: environment)
        let membership = ClusterWorkerMembershipRepository(store: store)
        let sampler = ClusterControlCapacitySampler(store: store)
        let restoreInventory = DaemonClusterRestoreInventory(store: store, auditRecorder: auditRecorder)
        while !Task.isCancelled {
            do {
                try await removal.resumePending()
                let cleanup = try? membership.workerRemovalCredential()
                let credential = try cleanup ?? membership.workerCredential()
                if cleanup == nil { try? rotation.cleanupRetiredCredentials() }
                try await enrollment.withServingListener { reservation in
                    let transport = try WorkerTransport(credential, installation: enrollment.installation, rotation: rotation, removalOnly: cleanup != nil)
                    let listener = try await ClusterQUICListener.listen(policy: enrollment.policy, adapter: transport.adapter)
                    if transport.proofRotation != nil { await reservation.cancelWhenRejoinStarts { listener.cancel() } }
                    await supervise(listener, membership: membership, transport: transport,
                                    sampler: sampler, removal: removal, rotation: rotation, planning: planning, execution: execution, store: store,
                                    restoreInventory: restoreInventory, auditRecorder: auditRecorder, gateway: gateway)
                }
            } catch {}
            do { try await Task.sleep(for: interval) }
            catch { return }
        }
    }

    private struct WorkerTransport: Sendable {
        let credential: ClusterWorkerMembershipRepository.Credential
        let adapter: ClusterNodeAgentTransportSecurityAdapter
        let proofRotation: UUID?
        let removalOnly: Bool
        let expiresAtMilliseconds: Int64

        init(
            _ credential: ClusterWorkerMembershipRepository.Credential,
            installation: ClusterWorkerEnrollmentInstallation, rotation: ClusterWorkerCertificateRotation, removalOnly: Bool = false
        ) throws {
            self.credential = credential
            self.removalOnly = removalOnly
            let now = Date()
            if !removalOnly, let proof = try rotation.pendingProofIdentity(role: .nodeAgentServer, now: now) {
                guard try rotation.isAwaitingProof(credential: credential, rotationUUID: proof.rotationUUID),
                      let generationValue = UInt64(exactly: credential.generation) else {
                    throw ClusterEnrolledLinkError.unauthorizedPeer
                }
                let cluster = ClusterID(uuid: credential.clusterUUID)
                let generation = try ClusterCertificateGeneration(generationValue)
                let authority = try ClusterCertificateAuthority(
                    clusterID: cluster, generation: generation, certificateDER: credential.authorityDER
                )
                guard authority.certificateSHA256 == credential.authoritySHA256 else {
                    throw ClusterEnrolledLinkError.unauthorizedPeer
                }
                adapter = try ClusterNodeAgentTransportSecurityAdapter(
                    side: .server, clusterID: cluster, localNodeID: ClusterNodeID(uuid: credential.nodeUUID),
                    peerNodeID: ClusterNodeID(uuid: credential.controlNodeUUID), peerGeneration: generation,
                    localIdentity: proof.identity,
                    trustBundle: ClusterCertificateTrustBundle(clusterID: cluster, activeGeneration: generation, authorities: [authority]),
                    nowMilliseconds: UInt64(ClusterEnrollmentToken.milliseconds(now))
                )
                proofRotation = proof.rotationUUID
                expiresAtMilliseconds = proof.expiresAtMilliseconds
            } else {
                adapter = try installation.serverTransport(for: credential, now: now, removalOnly: removalOnly)
                proofRotation = nil
                expiresAtMilliseconds = credential.expiresAtMilliseconds
            }
        }

        func isCurrent(membership: ClusterWorkerMembershipRepository, rotation: ClusterWorkerCertificateRotation) throws -> Bool {
            if removalOnly { return try membership.workerRemovalCredential() == credential }
            guard try membership.workerCredential() == credential else { return false }
            let awaiting = try rotation.isAwaitingProof(credential: credential, rotationUUID: proofRotation)
            return awaiting == (proofRotation != nil)
        }
    }

    private static func supervise(
        _ listener: ClusterQUICListener, membership: ClusterWorkerMembershipRepository, transport: WorkerTransport,
        sampler: ClusterControlCapacitySampler, removal: ClusterWorkerRemovalHandler, rotation: ClusterWorkerCertificateRotation,
        planning: ClusterWorkerLifecyclePlanning, execution: DaemonWorkerLifecycleExecution, store: SQLiteStateStore,
        restoreInventory: DaemonClusterRestoreInventory, auditRecorder: any ControlSecurityAuditRecording, gateway: DaemonClusterWorkerGateway
    ) async {
        await withTaskGroup(of: Void.self) { tasks in
            tasks.addTask {
                await withDiscardingTaskGroup { peers in
                    for await link in listener.links {
                        peers.addTask {
                            await serve(link, membership: membership, transport: transport, sampler: sampler,
                                        removal: removal, rotation: rotation, planning: planning, execution: execution, store: store,
                                        restoreInventory: restoreInventory, auditRecorder: auditRecorder, gateway: gateway)
                        }
                    }
                    peers.cancelAll()
                }
            }
            tasks.addTask {
                while !Task.isCancelled {
                    let current = (try? transport.isCurrent(membership: membership, rotation: rotation)) == true
                    let now = try? ClusterEnrolledLinkHandshake.milliseconds()
                    let unexpired = now.flatMap { observed in
                        UInt64(exactly: transport.expiresAtMilliseconds).map { $0 > observed }
                    } == true
                    guard unexpired, current || removal.isAcknowledging else { return }
                    do { try await Task.sleep(for: current ? interval : .milliseconds(100)) }
                    catch { return }
                }
            }
            if transport.proofRotation == nil, !transport.removalOnly {
                tasks.addTask {
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: .seconds(30)) }
                        catch { return }
                        try? rotation.cleanupRetiredCredentials()
                    }
                }
            }
            _ = await tasks.next()
            listener.cancel()
            tasks.cancelAll()
        }
        await listener.shutdown()
    }

    private static func serve(
        _ link: ClusterQUICLink, membership: ClusterWorkerMembershipRepository, transport: WorkerTransport,
        sampler: ClusterControlCapacitySampler, removal: ClusterWorkerRemovalHandler, rotation: ClusterWorkerCertificateRotation,
        planning: ClusterWorkerLifecyclePlanning, execution: DaemonWorkerLifecycleExecution, store: SQLiteStateStore,
        restoreInventory: DaemonClusterRestoreInventory, auditRecorder: any ControlSecurityAuditRecording, gateway: DaemonClusterWorkerGateway
    ) async {
        defer { link.cancel() }
        let credential = transport.credential
        guard case .client(let control) = link.authenticatedPeer,
              let minimumEpoch = UInt64(exactly: credential.membershipEpoch) else { return }
        let authorize: @Sendable (ClusterMembershipEpoch) throws -> ClusterSessionAuthority = { epoch in
            guard try transport.isCurrent(membership: membership, rotation: rotation) else {
                throw ClusterEnrolledLinkError.unauthorizedPeer
            }
            return try ClusterSessionAuthority(
                clusterID: control.peer.identity.clusterID, nodeID: control.peer.identity.nodeID,
                membershipEpoch: epoch, credentials: ClusterSessionCredentialCatalog([control.sessionCredential]),
                credentialGenerationAuthorizer: WorkerGate(membership: membership, transport: transport, rotation: rotation)
            )
        }
        @Sendable func authorizeSlice(
            _ target: UUID, _ release: String, _ handoff: ClusterSessionHandoff
        ) throws -> ClusterWorkerAssignmentAuthority {
            guard target == credential.nodeUUID,
                  handoff.clusterID == ClusterID(uuid: credential.clusterUUID),
                  handoff.nodeID == ClusterNodeID(uuid: credential.controlNodeUUID),
                  try transport.isCurrent(membership: membership, rotation: rotation) else {
                throw ClusterEnrolledLinkError.unauthorizedPeer
            }
            let expires = min(
                Double(handoff.expiresAtMilliseconds), Double(credential.expiresAtMilliseconds)
            ) / 1_000
            return try ClusterWorkerAssignmentAuthority(
                clusterUUID: credential.clusterUUID, nodeUUID: credential.nodeUUID,
                controlNodeUUID: credential.controlNodeUUID, caSHA256: credential.authoritySHA256,
                certificateGeneration: credential.generation, membershipEpoch: credential.membershipEpoch,
                controlRelease: release, expiresAt: Date(timeIntervalSince1970: expires)
            )
        }
        @Sendable func sliceOptions(_ request: ClusterWorkerPlanSliceRequest, confirmation: String? = nil) -> LifecycleCLIOptions {
            let command: LifecycleCommandKind = switch request.command {
            case .up: .up
            case .down: .down
            case .start: .start
            case .remove: .rm
            case .stop: .stop
            case .update: .update
            }
            return LifecycleCLIOptions(
                command: command, stateDatabasePath: store.path, confirmationPlanSHA256: confirmation,
                dryRun: confirmation == nil, runtimeProvider: request.runtimeProvider ?? .automatic,
                timeoutSeconds: request.timeoutSeconds, parallelism: request.parallelism
            )
        }
        let stageSecrets: ClusterEnrolledHeartbeat.SecretStageHandler?
        let authorizeSecretInstall: ClusterEnrolledHeartbeat.SecretInstallAuthorizer?
        if execution.environment.clusterSecretDeliveryEnabled == true, let storage = execution.environment.clusterWorkerSecretStorage {
            stageSecrets = { request, confirmation, handoff, requireLiveSession in
                let authority = try authorizeSlice(request.targetNodeUUID, request.controlRelease, handoff)
                return try execution.stageSecrets(
                    request, confirmation: confirmation, options: sliceOptions(request, confirmation: confirmation),
                    authority: authority, requireLiveSession: {
                        try requireLiveSession()
                        _ = try authorizeSlice(request.targetNodeUUID, request.controlRelease, handoff)
                    }
                )
            }
            authorizeSecretInstall = { request, handoff, requireLiveSession in
                let authority = try authorizeSlice(request.scope.nodeUUID, request.controlRelease, handoff)
                return try await ClusterWorkerSecretInstallation(store: store, storage: storage).authorize(
                    request, authority: authority, requireLiveSession: {
                        try requireLiveSession()
                        _ = try authorizeSlice(request.scope.nodeUUID, request.controlRelease, handoff)
                    }
                )
            }
        } else {
            stageSecrets = nil
            authorizeSecretInstall = nil
        }
        do {
            try await ClusterEnrolledHeartbeat.serve(
                on: link, timeout: exchangeTimeout,
                authorityForEpoch: { epoch in
                    // A higher control epoch is scoped to this session. It is not a local membership update.
                    guard epoch.value >= minimumEpoch else { throw ClusterEnrolledLinkError.unauthorizedPeer }
                    return try authorize(epoch)
                },
                sample: {
                    try sampleWorkerCapacity(store: store) {
                        try sampler.measure(nodeID: credential.nodeUUID)
                    }
                }, removal: removal,
                rotation: .init(
                    service: rotation, localWorker: credential.nodeUUID, localMembershipEpoch: credential.membershipEpoch,
                    localServerSHA256: transport.adapter.localIdentity.certificateSHA256, proofOnly: transport.proofRotation != nil
                ), removalOnly: transport.removalOnly, restoreInventoryAuthority: { epoch in
                    guard transport.proofRotation == nil, !removal.isAcknowledging,
                          Int64(exactly: epoch.value) != nil else { throw ClusterEnrolledLinkError.unauthorizedPeer }
                    return try authorize(epoch)
                }, restoreInventory: { bytes, session in
                    try await restoreInventory.reply(to: bytes, on: session, credential: credential)
                },
                planSlice: { request, handoff in
                    let authority = try authorizeSlice(request.targetNodeUUID, request.controlRelease, handoff)
                    let options = sliceOptions(request)
                    if let offer = request.offer {
                        if let start = request.start {
                            return try planning.previewStart(options: options, offer: offer, operationUUID: request.operationUUID,
                                assignmentGenerations: request.assignmentGenerations, start: start, authority: authority,
                                imageTrust: request.imageTrust).planSHA256
                        }
                        if let removal = request.removal {
                            return try planning.previewRemoval(
                                options: options, offer: offer, operationUUID: request.operationUUID,
                                assignmentGenerations: request.assignmentGenerations, down: removal.predecessor,
                                downOperation: removal.previousOperationUUID, authority: authority, cleanup: removal.cleanup == true
                            ).planSHA256
                        }
                        if let stop = request.supersededStop {
                            return try await ClusterWorkerSupersededStop(store: store, environment: execution.environment).preview(
                                offer, operation: request.operationUUID, predecessor: stop.predecessor,
                                previousOperation: stop.previousOperationUUID, timeoutSeconds: request.timeoutSeconds, authority: authority,
                                retainsLocalPlacements: stop.retainsLocalPlacements == true, retiresLocalPlacements: stop.retiresLocalPlacements == true
                            ).planSHA256
                        }
                        if let down = request.down {
                            do {
                                return try planning.previewDown(
                                    options: options, offer: offer, operationUUID: request.operationUUID,
                                    assignmentGenerations: request.assignmentGenerations, predecessor: down.predecessor,
                                    previousOperation: down.previousOperationUUID, scheduleSHA256: down.scheduleSHA256, authority: authority
                                ).planSHA256
                            } catch ClusterAssignmentStateError.staleAssignment {
                                _ = try authorizeSlice(request.targetNodeUUID, request.controlRelease, handoff)
                                try store.events.recordClusterPlanningRefusal(operation: request.operationUUID,
                                    worker: request.targetNodeUUID, reason: .staleAssignment)
                                throw ClusterWorkerPlanRefusal(nodeUUID: request.targetNodeUUID, reason: .staleAssignment)
                            }
                        }
                        do {
                            return try planning.preview(
                                options: options, offer: offer, operationUUID: request.operationUUID,
                                assignmentGenerations: request.assignmentGenerations, authority: authority, imageTrust: request.imageTrust,
                                endpointSlice: request.endpointSlice
                            ).planSHA256
                        } catch SchedulerAdmissionError.insufficientCapacity(let node, _, _) where node == request.targetNodeUUID {
                            _ = try authorizeSlice(request.targetNodeUUID, request.controlRelease, handoff)
                            try store.events.recordClusterPlanningRefusal(operation: request.operationUUID, worker: node, reason: .insufficientCapacity)
                            throw ClusterWorkerPlanRefusal(nodeUUID: request.targetNodeUUID, reason: .insufficientCapacity)
                        } catch RuntimeProviderSelectionError.providerUnavailable, RuntimeProviderSelectionError.noCompatibleProvider {
                            _ = try authorizeSlice(request.targetNodeUUID, request.controlRelease, handoff)
                            try store.events.recordClusterPlanningRefusal(operation: request.operationUUID,
                                worker: request.targetNodeUUID, reason: .providerUnavailable)
                            throw ClusterWorkerPlanRefusal(nodeUUID: request.targetNodeUUID, reason: .providerUnavailable)
                        } catch LifecycleCommandRunnerError.invalidLocalImageEvidence, LifecycleCommandRunnerError.missingLocalImage {
                            _ = try authorizeSlice(request.targetNodeUUID, request.controlRelease, handoff)
                            try store.events.recordClusterPlanningRefusal(operation: request.operationUUID, worker: request.targetNodeUUID, reason: .imageUnavailable)
                            throw ClusterWorkerPlanRefusal(nodeUUID: request.targetNodeUUID, reason: .imageUnavailable)
                        }
                    }
                    guard let binding = request.binding else { throw ClusterEnrolledLinkError.invalidHandshake }
                    return try planning.plan(
                        options: options, binding: binding, operationUUID: request.operationUUID,
                        assignmentGenerations: request.assignmentGenerations
                    ).planSHA256
                },
                planRollingUpdate: { request, handoff in
                    let authority = try authorizeSlice(request.observation.target.nodeUUID, request.controlRelease, handoff)
                    return try await ClusterWorkerRollingUpdatePlanning.plan(
                        request, authority: authority, store: store, runtime: execution.environment.runtimeAdapterForProvider
                    )
                },
                prepareRollingUpdate: { request, handoff, requireLiveSession in
                    let plan = request.plan
                    let authorization = request.authorization
                    let authority = try authorizeSlice(plan.observation.target.nodeUUID, plan.controlRelease, handoff)
                    let prepared = try await ClusterWorkerRollingUpdatePlanning.prepare(
                        plan, authorization: authorization, authority: authority, store: store,
                        runtime: execution.environment.runtimeAdapterForProvider,
                        requireLiveSession: {
                            try requireLiveSession()
                            _ = try authorizeSlice(plan.observation.target.nodeUUID, plan.controlRelease, handoff)
                        }
                    )
                    return .init(planSHA256: prepared.authorization.planSHA256,
                        previousResourceUUID: authorization.dispatch.previousResourceUUID,
                        replacementResourceUUID: authorization.dispatch.replacementResourceUUID)
                },
                executeRollingUpdate: { request, handoff, requireLiveSession in
                    let node = request.authorization.dispatch.permit.target.nodeUUID
                    let authority = try authorizeSlice(node, request.controlRelease, handoff)
                    return try await execution.executeRollingUpdate(request, authority: authority, requireLiveSession: {
                        try requireLiveSession()
                        _ = try authorizeSlice(node, request.controlRelease, handoff)
                    })
                },
                executeSlice: { request, confirmation, handoff, requireLiveSession in
                    let authority = try authorizeSlice(request.targetNodeUUID, request.controlRelease, handoff)
                    return try await execution.execute(
                        request, confirmation: confirmation, options: sliceOptions(request, confirmation: confirmation),
                        authority: authority, requireLiveSession: requireLiveSession
                    )
                },
                executeRun: { request, handoff, requireLiveSession in
                    let node = request.intent.nodeUUID
                    let authority = try authorizeSlice(node, request.controlRelease, handoff)
                    return try await DaemonWorkerRunExecution.execute(request, store: store,
                        environment: execution.environment, authority: authority) {
                        try requireLiveSession()
                        _ = try authorizeSlice(node, request.controlRelease, handoff)
                    }
                },
                previewRun: { request, handoff, requireLiveSession in
                    let node = request.nodeUUID
                    let authority = try authorizeSlice(node, request.controlRelease, handoff)
                    return try await DaemonWorkerRunExecution.preview(request, store: store,
                        environment: execution.environment, authority: authority) {
                        try requireLiveSession()
                        _ = try authorizeSlice(node, request.controlRelease, handoff)
                    }
                },
                deliverReadiness: { request, handoff in
                    let authority = try authorizeSlice(request.targetNodeUUID, request.controlRelease, handoff)
                    try ClusterAssignedReadinessDelivery(store: store).receive(
                        request.facts, binding: request.binding, operationUUID: request.operationUUID, authority: authority
                    )
                },
                collectReadiness: { request, handoff in
                    let authority = try authorizeSlice(request.targetNodeUUID, request.controlRelease, handoff)
                    let collector = ClusterAssignedReadinessCollection(
                        store: store, runtime: execution.environment.runtimeAdapterForProvider,
                        allowRecordingInventory: execution.environment.clusterWorkerResetRuntimeMode.allowsRecordingInventory,
                        probe: { try await execution.readiness.sample($0) }
                    )
                    return try await collector.collect(
                        request.targets, binding: request.binding, operationUUID: request.operationUUID, authority: authority
                    )
                },
                observeReplicas: { request, handoff in
                    let authority = try authorizeSlice(request.targetNodeUUID, request.controlRelease, handoff)
                    let collector = ClusterAssignedReadinessCollection(
                        store: store, runtime: execution.environment.runtimeAdapterForProvider,
                        allowRecordingInventory: execution.environment.clusterWorkerResetRuntimeMode.allowsRecordingInventory,
                        probe: { try await execution.readiness.sample($0) }
                    )
                    return try await collector.observeReplicas(
                        request.targets, binding: request.binding, operationUUID: request.operationUUID, authority: authority
                    )
                },
                readReplicaLogs: { request, handoff, requireLive in
                    let target = request.target
                    let authority = try authorizeSlice(target.targetNodeUUID, target.controlRelease, handoff)
                    let collector = ClusterAssignedReadinessCollection(
                        store: store, runtime: execution.environment.runtimeAdapterForProvider,
                        allowRecordingInventory: execution.environment.clusterWorkerResetRuntimeMode.allowsRecordingInventory
                    )
                    return try await DaemonClusterReplicaLogs.workerRead(request, authority: authority, collector: collector,
                                                                         audit: auditRecorder) {
                        try requireLive()
                        _ = try authorizeSlice(target.targetNodeUUID, target.controlRelease, handoff)
                    }
                },
                executeReplica: { request, handoff, requireLive in
                    let target = request.target
                    let authority = try authorizeSlice(target.targetNodeUUID, target.controlRelease, handoff)
                    let collector = ClusterAssignedReadinessCollection(store: store, runtime: execution.environment.runtimeAdapterForProvider,
                        allowRecordingInventory: execution.environment.clusterWorkerResetRuntimeMode.allowsRecordingInventory)
                    return try await DaemonClusterReplicaExec.workerExecute(request, authority: authority, collector: collector,
                        store: store, audit: auditRecorder, commandRunner: DaemonClusterReplicaExec.commandRunner(environment: execution.environment)) {
                        try requireLive()
                        _ = try authorizeSlice(target.targetNodeUUID, target.controlRelease, handoff)
                    }
                },
                collectEvents: { request, handoff, operation in
                    guard request.targetNodeUUID == credential.nodeUUID,
                          handoff.clusterID == ClusterID(uuid: credential.clusterUUID),
                          handoff.nodeID == ClusterNodeID(uuid: credential.controlNodeUUID),
                          try transport.isCurrent(membership: membership, rotation: rotation) else {
                        throw ClusterEnrolledLinkError.unauthorizedPeer
                    }
                    let reply = try DaemonClusterRemoteEvents.workerPage(request, store: store, operationUUID: operation)
                    guard try transport.isCurrent(membership: membership, rotation: rotation) else {
                        throw ClusterEnrolledLinkError.unauthorizedPeer
                    }
                    try DaemonClusterRemoteEvents.recordPageExchange(reply, query: request, operation: operation,
                        control: credential.controlNodeUUID, side: .worker, recorder: auditRecorder)
                    return reply
                },
                acceptedGeneration: { request, handoff in
                    let authority = try authorizeSlice(request.targetNodeUUID, request.controlRelease, handoff)
                    return try ClusterWorkerAssignmentJournal(store: store).acceptedGeneration(
                        project: request.projectUUID, authority: authority
                    )
                }, prepareImage: { request, handoff, requireLiveSession in
                    let authority = try authorizeSlice(request.nodeUUID, request.controlRelease, handoff)
                    let authorize: @Sendable () throws -> Void = {
                        try requireLiveSession()
                        _ = try authorizeSlice(request.nodeUUID, request.controlRelease, handoff)
                    }
                    return try await DaemonClusterWorkerImagePull.prepare(
                        request, control: authority.controlNodeUUID, events: store.events, audit: auditRecorder, authorize: authorize
                    ) {
                        try await ClusterWorkerImagePreparation.pull(request, authority: authority, store: store,
                            environment: execution.environment, requireLiveSession: authorize)
                    }
                }, stageSecrets: stageSecrets, authorizeSecretInstall: authorizeSecretInstall,
                serviceStream: { request, handoff, requireLiveSession in
                    let target = request.target
                    let authority = try authorizeSlice(credential.nodeUUID, target.controlRelease, handoff)
                    let collector = ClusterAssignedReadinessCollection(store: store, runtime: execution.environment.runtimeAdapterForProvider,
                        allowRecordingInventory: execution.environment.clusterWorkerResetRuntimeMode.allowsRecordingInventory,
                        probe: { try await execution.readiness.sample($0) })
                    let authorize: @Sendable () throws -> Void = {
                        try requireLiveSession()
                        _ = try authorizeSlice(credential.nodeUUID, target.controlRelease, handoff)
                    }
                    return try await DaemonClusterWorkerService.open(request, store: store, authority: authority,
                                                                     collector: collector, requireLiveSession: authorize)
                }, gatewayReadiness: { update, transport, handoff, requireLiveSession in
                    let authorize: @Sendable () throws -> Void = {
                        try requireLiveSession()
                        _ = try authorizeSlice(update.targetNodeUUID, update.controlRelease, handoff)
                    }
                    try gateway.updateReadiness(update, on: transport, authorize: authorize)
                }, registerWorkerRelay: { transport, handoff, requireLiveSession in
                    let authorize: @Sendable () throws -> Void = {
                        try requireLiveSession()
                        _ = try authorizeSlice(credential.nodeUUID, HostwrightIdentity.version, handoff)
                    }
                    try authorize()
                    return gateway.register(transport, authorize: authorize)
                }, executionAuditRecorder: auditRecorder, onOrdinaryLinkState: { state, operationUUID in
                    recordWorkerLinkState(state, operationUUID: operationUUID, nodeUUID: credential.nodeUUID, events: store.events)
                }
            )
        } catch {}
    }

    static func recordWorkerLinkState(
        _ state: ClusterEnrolledHeartbeat.LinkState, operationUUID: UUID, nodeUUID: UUID, events: EventLedger
    ) {
        let kind: ClusterEventKind = switch state {
        case .connected: .linkConnected
        case .heartbeatServed: .linkHeartbeat
        case .disconnected: .linkDisconnected
        }
        try? events.appendClusterEvent(kind, operation: .init(clusterOperationUUID: operationUUID), nodeUUID: nodeUUID)
    }

    private struct WorkerGate: ClusterSessionCredentialGenerationAuthorizing {
        let membership: ClusterWorkerMembershipRepository
        let transport: WorkerTransport
        let rotation: ClusterWorkerCertificateRotation

        func permits(_ peer: ClusterSessionCredential, nowMilliseconds: UInt64) throws -> Bool {
            let credential = transport.credential
            guard case .x509(let binding) = peer.provenance,
                  binding.authorityCertificateSHA256 == credential.authoritySHA256,
                  binding.identity.generation.value == UInt64(exactly: credential.generation),
                  UInt64(exactly: transport.expiresAtMilliseconds).map({ $0 > nowMilliseconds }) == true else { return false }
            return try transport.isCurrent(membership: membership, rotation: rotation)
        }
    }
}
