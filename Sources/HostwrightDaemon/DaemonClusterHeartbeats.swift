import Foundation
import HostwrightCluster
import HostwrightState
import Network

enum DaemonClusterHeartbeats {
    private static let batchSize = 8
    private static let interval = Duration.seconds(2)
    private static let handshakeTimeout = Duration.seconds(3)
    private static let exchangeTimeout = Duration.seconds(5)
    private static let deliveryTimeout = Duration.seconds(2)

    static func control(store: SQLiteStateStore, enrollment: ClusterEnrollmentAuthority) async {
        let authorityRepository = ClusterWorkerRemovalRepository(store: store)
        let endpoints = ClusterWorkerEndpointRepository(store: store)
        let roster = ClusterNodeRepository(store: store)
        let clock = ContinuousClock()
        while !Task.isCancelled {
            let nextTick = clock.now + interval
            do {
                if let authority = try authorityRepository.controlAuthority() {
                    try await sweep(authority: authority, enrollment: enrollment, endpoints: endpoints,
                                    authorityRepository: authorityRepository, roster: roster)
                }
            } catch {}
            do { try await clock.sleep(until: nextTick) }
            catch { return }
        }
    }

    private static func sweep(
        authority: ClusterWorkerRemovalAuthority, enrollment: ClusterEnrollmentAuthority,
        endpoints: ClusterWorkerEndpointRepository, authorityRepository: ClusterWorkerRemovalRepository, roster: ClusterNodeRepository
    ) async throws {
        var targets = try endpoints.activeEndpoints(
            generation: authority.authorityGeneration, after: nil, limit: batchSize, now: Date()
        )
        guard !targets.isEmpty else { return }
        let material = try enrollment.controlTransportMaterial(for: authority)
        while !Task.isCancelled && !targets.isEmpty {
            await withTaskGroup(of: Void.self) { group in
                for target in targets {
                    group.addTask {
                        _ = try? await poll(
                            target, authority: authority, identity: material.identity, trust: material.trust,
                            authorityRepository: authorityRepository, roster: roster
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
        identity: ClusterCertificateIdentityHandle, trust: ClusterCertificateTrustBundle,
        authorityRepository: ClusterWorkerRemovalRepository, roster: ClusterNodeRepository
    ) async throws {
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
        defer { link.cancel() }
        guard case .server(let peer) = link.authenticatedPeer, peer.certificateSHA256 == target.serverSHA256,
              peer.authorityCertificateSHA256 == authority.authoritySHA256 else {
            throw ClusterEnrolledLinkError.unauthorizedPeer
        }
        try authorityRepository.requireActiveWorker(
            target.nodeUUID, authority: authority, presentedLeaf: .server(peer.certificateSHA256)
        )
        let response = try await ClusterEnrolledHeartbeat.fetch(
            on: link, controlIdentity: adapter.localIdentity, membershipEpoch: ClusterMembershipEpoch(epoch), timeout: exchangeTimeout
        )
        try Task.checkCancellation()
        try roster.recordWorkerReport(
            response.capacity, authenticatedWorker: .init(
                clusterUUID: authority.clusterUUID, nodeUUID: target.nodeUUID,
                certificateGeneration: authority.authorityGeneration,
                authoritySHA256: response.worker.authorityCertificateSHA256,
                presentedLeaf: .server(response.worker.certificateSHA256)
            ), authority: authority
        )
    }

    static func worker(store: SQLiteStateStore, enrollment: DaemonClusterEnrollment.Worker) async {
        let membership = ClusterWorkerMembershipRepository(store: store)
        let sampler = ClusterControlCapacitySampler(store: store)
        while !Task.isCancelled {
            do {
                let credential = try membership.workerCredential()
                let adapter = try enrollment.installation.serverTransport(for: credential, now: Date())
                let listener = try await ClusterQUICListener.listen(policy: enrollment.policy, adapter: adapter)
                await supervise(listener, membership: membership, credential: credential, sampler: sampler)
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
            try await link.waitForShutdown(timeout: deliveryTimeout)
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
