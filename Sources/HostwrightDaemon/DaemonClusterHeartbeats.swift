import Foundation
import HostwrightCluster
import HostwrightState
import Network

enum DaemonClusterHeartbeats {
    private static let batchSize = 8
    private static let interval = Duration.seconds(2)
    private static let handshakeTimeout = Duration.seconds(3)
    private static let exchangeTimeout = Duration.seconds(5)
    private struct WorkerLink: Sendable {
        let target: ClusterWorkerEndpointRepository.Endpoint
        let authority: ClusterWorkerRemovalAuthority
        let session: ClusterEnrolledHeartbeat.ControlSession
    }

    static func start(
        store: SQLiteStateStore, control: ClusterEnrollmentAuthority?, worker: DaemonClusterEnrollment.Worker?
    ) -> Task<Void, Never>? {
        if let control {
            return Task {
                await withTaskGroup(of: Void.self) { tasks in
                    tasks.addTask { await DaemonClusterEnrollment.poll(control) }
                    tasks.addTask { await Self.control(store: store, enrollment: control) }
                    await tasks.waitForAll()
                }
            }
        }
        return worker.map { enrollment in
            Task { await Self.worker(store: store, enrollment: enrollment) }
        }
    }

    static func control(store: SQLiteStateStore, enrollment: ClusterEnrollmentAuthority) async {
        let authorityRepository = ClusterWorkerRemovalRepository(store: store)
        let endpoints = ClusterWorkerEndpointRepository(store: store)
        let roster = ClusterNodeRepository(store: store)
        let clock = ContinuousClock()
        var links: [UUID: WorkerLink] = [:]
        defer { closeAll(&links) }
        while !Task.isCancelled {
            let nextTick = clock.now + interval
            do {
                if let authority = try authorityRepository.controlAuthority() {
                    try await sweep(authority: authority, enrollment: enrollment, endpoints: endpoints,
                                    authorityRepository: authorityRepository, roster: roster, links: &links)
                } else {
                    closeAll(&links)
                }
            } catch {
                closeAll(&links)
            }
            do { try await clock.sleep(until: nextTick) }
            catch { return }
        }
    }

    private static func closeAll(_ links: inout [UUID: WorkerLink]) {
        for worker in links.values { worker.session.cancel() }
        links.removeAll()
    }

    private static func sweep(
        authority: ClusterWorkerRemovalAuthority, enrollment: ClusterEnrollmentAuthority,
        endpoints: ClusterWorkerEndpointRepository, authorityRepository: ClusterWorkerRemovalRepository,
        roster: ClusterNodeRepository, links: inout [UUID: WorkerLink]
    ) async throws {
        var seen = Set<UUID>()
        defer {
            for absent in Set(links.keys).subtracting(seen) {
                links.removeValue(forKey: absent)?.session.cancel()
            }
        }
        var targets = try endpoints.activeEndpoints(
            generation: authority.authorityGeneration, after: nil, limit: batchSize, now: Date()
        )
        while !Task.isCancelled && !targets.isEmpty {
            await withTaskGroup(of: (UUID, WorkerLink?).self) { group in
                for target in targets {
                    seen.insert(target.nodeUUID)
                    let previous = links[target.nodeUUID]
                    group.addTask {
                        let current = try? await poll(
                            target, authority: authority, previous: previous, enrollment: enrollment,
                            authorityRepository: authorityRepository, roster: roster
                        )
                        return (target.nodeUUID, current)
                    }
                }
                for await (node, current) in group {
                    if let current {
                        links[node] = current
                    } else {
                        links.removeValue(forKey: node)?.session.cancel()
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
        previous: WorkerLink?, enrollment: ClusterEnrollmentAuthority,
        authorityRepository: ClusterWorkerRemovalRepository, roster: ClusterNodeRepository
    ) async throws -> WorkerLink {
        try authorityRepository.requireActiveWorker(
            target.nodeUUID, authority: authority, presentedLeaf: .server(target.serverSHA256)
        )
        let worker: WorkerLink
        if let previous, previous.target == target, previous.authority == authority {
            worker = previous
        } else {
            previous?.session.cancel()
            worker = WorkerLink(
                target: target, authority: authority,
                session: try await connect(target, authority: authority, enrollment: enrollment,
                                           authorityRepository: authorityRepository)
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
            return worker
        } catch {
            worker.session.cancel()
            throw error
        }
    }

    private static func connect(
        _ target: ClusterWorkerEndpointRepository.Endpoint, authority: ClusterWorkerRemovalAuthority,
        enrollment: ClusterEnrollmentAuthority, authorityRepository: ClusterWorkerRemovalRepository
    ) async throws -> ClusterEnrolledHeartbeat.ControlSession {
        let (identity, trust) = try enrollment.controlTransportMaterial(for: authority)
        guard let generation = UInt64(exactly: authority.authorityGeneration),
              let epoch = UInt64(exactly: authority.membershipEpoch),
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
        do {
            guard case .server(let peer) = link.authenticatedPeer, peer.certificateSHA256 == target.serverSHA256,
                  peer.authorityCertificateSHA256 == authority.authoritySHA256 else {
                throw ClusterEnrolledLinkError.unauthorizedPeer
            }
            try authorityRepository.requireActiveWorker(
                target.nodeUUID, authority: authority, presentedLeaf: .server(peer.certificateSHA256)
            )
            return try await ClusterEnrolledHeartbeat.establishControl(
                on: link, controlIdentity: adapter.localIdentity, membershipEpoch: ClusterMembershipEpoch(epoch), timeout: exchangeTimeout
            )
        } catch {
            link.cancel()
            throw error
        }
    }

    static func worker(store: SQLiteStateStore, enrollment: DaemonClusterEnrollment.Worker) async {
        let membership = ClusterWorkerMembershipRepository(store: store)
        let sampler = ClusterControlCapacitySampler(store: store)
        while !Task.isCancelled {
            do {
                let credential = try membership.workerCredential()
                _ = try await enrollment.withListenerPort {
                    let adapter = try enrollment.installation.serverTransport(for: credential, now: Date())
                    let listener = try await ClusterQUICListener.listen(policy: enrollment.policy, adapter: adapter)
                    await supervise(listener, membership: membership, credential: credential, sampler: sampler)
                }
            } catch {}
            do { try await Task.sleep(for: interval) }
            catch { return }
        }
    }

    private static func supervise(
        _ listener: ClusterQUICListener, membership: ClusterWorkerMembershipRepository,
        credential: ClusterWorkerMembershipRepository.Credential, sampler: ClusterControlCapacitySampler
    ) async {
        await withTaskGroup(of: Void.self) { tasks in
            tasks.addTask {
                await withDiscardingTaskGroup { peers in
                    for await link in listener.links {
                        peers.addTask {
                            await serve(link, membership: membership, credential: credential, sampler: sampler)
                        }
                    }
                    peers.cancelAll()
                }
            }
            tasks.addTask {
                while !Task.isCancelled {
                    guard (try? membership.workerCredential()) == credential,
                          let now = try? ClusterEnrolledLinkHandshake.milliseconds(),
                          UInt64(exactly: credential.expiresAtMilliseconds).map({ $0 > now }) == true else { return }
                    do { try await Task.sleep(for: interval) }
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
        credential: ClusterWorkerMembershipRepository.Credential, sampler: ClusterControlCapacitySampler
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
                sample: { try sampler.measure(nodeID: credential.nodeUUID) }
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
