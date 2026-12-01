import Foundation
import HostwrightCluster
import HostwrightState
import Network

enum DaemonClusterHeartbeats {
    private static let batchSize = 8
    private static let interval = Duration.seconds(2)
    private static let handshakeTimeout = Duration.seconds(3)
    private static let exchangeTimeout = Duration.seconds(5)
    static func control(
        store: SQLiteStateStore, enrollment: ClusterEnrollmentAuthority, links: DaemonClusterControlLinks
    ) async {
        let authorityRepository = ClusterWorkerRemovalRepository(store: store)
        let endpoints = ClusterWorkerEndpointRepository(store: store)
        let roster = ClusterNodeRepository(store: store)
        let clock = ContinuousClock()
        defer { links.discardAbsent([]) }
        while !Task.isCancelled {
            let nextTick = clock.now + interval
            do {
                if let authority = try authorityRepository.controlAuthority() {
                    try await sweep(authority: authority, enrollment: enrollment, endpoints: endpoints,
                                    authorityRepository: authorityRepository, roster: roster, links: links)
                } else {
                    links.discardAbsent([])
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
        roster: ClusterNodeRepository, links: DaemonClusterControlLinks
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
                            authorityRepository: authorityRepository, roster: roster, links: links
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
        roster: ClusterNodeRepository, links: DaemonClusterControlLinks
    ) async throws {
        let previous = links.link(for: target.nodeUUID)
        let worker: DaemonClusterControlLinks.Link
        if let previous, previous.target == target, previous.authority == authority {
            do {
                try authorityRepository.requireActiveWorker(
                    target.nodeUUID, authority: authority, presentedLeaf: .server(target.serverSHA256)
                )
            } catch {
                links.discard(previous)
                throw error
            }
            worker = previous
        } else {
            worker = try await establish(
                target, authority: authority, enrollment: enrollment, repository: authorityRepository, links: links
            )
        }
        do {
            let capacity = try await worker.session.readCapacity(timeout: exchangeTimeout)
            try Task.checkCancellation()
            try roster.recordWorkerReport(
                capacity, authenticatedWorker: .init(
                    clusterUUID: authority.clusterUUID, nodeUUID: target.nodeUUID,
                    certificateGeneration: authority.authorityGeneration,
                    authoritySHA256: worker.session.worker.authorityCertificateSHA256,
                    presentedLeaf: .server(worker.session.worker.certificateSHA256)
                ), authority: authority
            )
        } catch {
            links.discard(worker)
            throw error
        }
    }

    private static func establish(
        _ target: ClusterWorkerEndpointRepository.Endpoint, authority: ClusterWorkerRemovalAuthority,
        enrollment: ClusterEnrollmentAuthority, repository: ClusterWorkerRemovalRepository, links: DaemonClusterControlLinks
    ) async throws -> DaemonClusterControlLinks.Link {
        let session = try await connect(target, authority: authority, enrollment: enrollment, authorityRepository: repository)
        let entry = DaemonClusterControlLinks.Link(target: target, authority: authority, session: session)
        do {
            try links.register(entry, repository: repository)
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

    static func deliverRevokedRemoval(
        _ intent: ClusterWorkerRemovalIntent, enrollment: ClusterEnrollmentAuthority,
        repository: ClusterWorkerRemovalRepository, endpoints: ClusterWorkerEndpointRepository
    ) async throws {
        guard try repository.removal(for: intent.workerUUID) == intent,
              let authority = try repository.controlAuthority(), authority.clusterUUID == intent.clusterUUID,
              authority.controlNodeUUID == intent.controlNodeUUID, authority.membershipEpoch >= intent.revokedEpoch,
              authority.authorityGeneration == intent.authorityGeneration, authority.authoritySHA256 == intent.authoritySHA256,
              let target = try endpoints.revokedEndpoint(for: intent) else { throw ClusterEnrolledLinkError.unauthorizedPeer }
        let (link, identity) = try await connectPinned(target, authority: authority, enrollment: enrollment)
        defer { link.cancel() }
        guard try repository.controlAuthority() == authority,
              try repository.removal(for: intent.workerUUID) == intent else { throw ClusterEnrolledLinkError.unauthorizedPeer }
        try await ClusterEnrolledHeartbeat.deliverRevokedRemoval(intent, on: link, controlIdentity: identity, timeout: .seconds(4))
    }

    private static func connectPinned(
        _ target: ClusterWorkerEndpointRepository.Endpoint, authority: ClusterWorkerRemovalAuthority,
        enrollment: ClusterEnrollmentAuthority
    ) async throws -> (ClusterQUICLink, ClusterNodeAgentTransportIdentity) {
        let (identity, trust) = try enrollment.controlTransportMaterial(for: authority)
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
        store: SQLiteStateStore, enrollment: DaemonClusterEnrollment.Worker, removal: ClusterWorkerRemovalHandler
    ) async {
        let membership = ClusterWorkerMembershipRepository(store: store)
        let sampler = ClusterControlCapacitySampler(store: store)
        while !Task.isCancelled {
            do {
                try await removal.resumePending()
                let credential = try membership.workerCredential()
                _ = try await enrollment.withListenerPort {
                    let adapter = try enrollment.installation.serverTransport(for: credential, now: Date())
                    let listener = try await ClusterQUICListener.listen(policy: enrollment.policy, adapter: adapter)
                    await supervise(listener, membership: membership, credential: credential, sampler: sampler, removal: removal)
                }
            } catch {}
            do { try await Task.sleep(for: interval) }
            catch { return }
        }
    }

    private static func supervise(
        _ listener: ClusterQUICListener, membership: ClusterWorkerMembershipRepository,
        credential: ClusterWorkerMembershipRepository.Credential, sampler: ClusterControlCapacitySampler,
        removal: ClusterWorkerRemovalHandler
    ) async {
        await withTaskGroup(of: Void.self) { tasks in
            tasks.addTask {
                await withDiscardingTaskGroup { peers in
                    for await link in listener.links {
                        peers.addTask {
                            await serve(link, membership: membership, credential: credential, sampler: sampler, removal: removal)
                        }
                    }
                    peers.cancelAll()
                }
            }
            tasks.addTask {
                while !Task.isCancelled {
                    let current = (try? membership.workerCredential()) == credential
                    let now = try? ClusterEnrolledLinkHandshake.milliseconds()
                    let unexpired = now.flatMap { observed in
                        UInt64(exactly: credential.expiresAtMilliseconds).map { $0 > observed }
                    } == true
                    guard unexpired, current || removal.isAcknowledging else { return }
                    do { try await Task.sleep(for: current ? interval : .milliseconds(100)) }
                    catch { return }
                }
            }
            _ = await tasks.next()
            listener.cancel()
            tasks.cancelAll()
        }
        await listener.shutdown()
    }

    private static func serve(
        _ link: ClusterQUICLink, membership: ClusterWorkerMembershipRepository,
        credential: ClusterWorkerMembershipRepository.Credential, sampler: ClusterControlCapacitySampler,
        removal: ClusterWorkerRemovalHandler
    ) async {
        defer { link.cancel() }
        guard case .client(let control) = link.authenticatedPeer,
              let minimumEpoch = UInt64(exactly: credential.membershipEpoch) else { return }
        do {
            try await ClusterEnrolledHeartbeat.serve(
                on: link, timeout: exchangeTimeout,
                authorityForEpoch: { epoch in
                    // This temporary epoch is scoped to a capacity reply. It never updates the worker ledger.
                    guard epoch.value >= minimumEpoch, try membership.workerCredential() == credential else {
                        throw ClusterEnrolledLinkError.unauthorizedPeer
                    }
                    return try ClusterSessionAuthority(
                        clusterID: control.peer.identity.clusterID, nodeID: control.peer.identity.nodeID,
                        membershipEpoch: epoch, credentials: ClusterSessionCredentialCatalog([control.sessionCredential]),
                        credentialGenerationAuthorizer: WorkerGate(membership: membership, credential: credential)
                    )
                },
                sample: { try sampler.measure(nodeID: credential.nodeUUID) }, removal: removal
            )
        } catch {}
    }

    private struct WorkerGate: ClusterSessionCredentialGenerationAuthorizing {
        let membership: ClusterWorkerMembershipRepository
        let credential: ClusterWorkerMembershipRepository.Credential

        func permits(_ peer: ClusterSessionCredential, nowMilliseconds: UInt64) throws -> Bool {
            guard case .x509(let binding) = peer.provenance,
                  binding.authorityCertificateSHA256 == credential.authoritySHA256,
                  binding.identity.generation.value == UInt64(exactly: credential.generation),
                  UInt64(exactly: credential.expiresAtMilliseconds).map({ $0 > nowMilliseconds }) == true else { return false }
            return try membership.workerCredential() == credential
        }
    }
}
