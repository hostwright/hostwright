import Foundation
import Network
import XCTest

@testable import HostwrightCluster
import HostwrightClusterTestSupport
import HostwrightControlPlane
import HostwrightScheduler
import HostwrightState

final class ClusterEnrolledHeartbeatInMemoryTests: XCTestCase {
    private let timeout: Duration = .seconds(5)

    func testPinnedNativeLinkAuthenticatesChallengeAndReturnsWorkerCapacity() async throws {
        let timeout = self.timeout
        let fixture = try HeartbeatFixture()
        let (listener, port) = try await ClusterQUICListener.listenLoopbackForTests(adapter: fixture.worker)
        do {
            async let accepted = withQUICTimeout(timeout) {
                var arrivals = listener.links.makeAsyncIterator()
                let next = await arrivals.next()
                return try XCTUnwrap(next)
            }
            let control = try await ClusterQUICLink.connect(host: "127.0.0.1", port: port, adapter: fixture.control)
            defer { control.cancel() }
            let worker = try await accepted
            guard case .client(let peer) = worker.authenticatedPeer else {
                throw ClusterEnrolledLinkError.unauthorizedPeer
            }
            let report = fixture.report
            let epoch = ClusterMembershipEpoch(2)
            let server = Task {
                try await ClusterEnrolledHeartbeat.serve(
                    on: worker, timeout: timeout, authorityForEpoch: { proposed in
                        guard proposed == epoch else { throw ClusterEnrolledLinkError.unauthorizedPeer }
                        return try ClusterSessionAuthority(
                            clusterID: peer.peer.identity.clusterID, nodeID: peer.peer.identity.nodeID,
                            membershipEpoch: proposed, credentials: ClusterSessionCredentialCatalog([peer.sessionCredential]),
                            credentialGenerationAuthorizer: ExactControlCredential(peer: peer.peer)
                        )
                    }, sample: { report }
                )
            }
            defer { server.cancel() }
            let session = try await ClusterEnrolledHeartbeat.establishControl(
                on: control, controlIdentity: fixture.control.localIdentity, membershipEpoch: epoch, timeout: timeout
            )
            defer { session.cancel() }
            let received = try await session.readCapacity(timeout: timeout)
            XCTAssertEqual(received, report)
            XCTAssertEqual(session.worker.certificateSHA256, fixture.worker.localIdentity.certificateSHA256)
            XCTAssertEqual(peer.peer.certificateSHA256, fixture.control.localIdentity.certificateSHA256)
        } catch {
            await listener.shutdown()
            throw error
        }
        await listener.shutdown()
    }

    func testWorkerAllowlistRejectsLoopbackOutsideItsCIDR() async throws {
        let fixture = try HeartbeatFixture()
        let (listener, port) = try await ClusterQUICListener.listenLoopbackForTests(
            adapter: fixture.worker, allowedPeerCIDRs: ["192.0.2.1/32"]
        )
        do {
            let link = try await ClusterQUICLink.connect(
                host: "127.0.0.1", port: port, adapter: fixture.control, handshakeTimeout: .seconds(1)
            )
            link.cancel()
            XCTFail("A worker admitted a peer outside its IP allowlist")
        } catch {
            XCTAssertTrue(error is NWError || error is ClusterQUICLinkError)
        }
        await listener.shutdown()
    }
}

private struct ExactControlCredential: ClusterSessionCredentialGenerationAuthorizing {
    let peer: ClusterCertificatePeer

    func permits(_ credential: ClusterSessionCredential, nowMilliseconds: UInt64) throws -> Bool {
        try credential == peer.sessionCredential()
            && peer.notValidBeforeMilliseconds <= nowMilliseconds && nowMilliseconds < peer.notValidAfterMilliseconds
    }
}

private struct HeartbeatFixture {
    let control: ClusterNodeAgentTransportSecurityAdapter
    let worker: ClusterNodeAgentTransportSecurityAdapter
    let report: ClusterNodeCapacityReport

    init() throws {
        let now = Date()
        let observed = ISO8601DateFormatter().string(from: now)
        let cluster = ClusterID(uuid: UUID())
        let controlID = ClusterNodeID(uuid: UUID())
        let workerUUID = UUID()
        let workerID = ClusterNodeID(uuid: workerUUID)
        let generation = try ClusterCertificateGeneration(1)
        let authority = try RotationLoopbackCA(cluster: cluster, generation: generation, now: now) {
            ClusterCertificateIdentityHandle(identity: $0, certificateChain: $1, credential: $2)
        }
        let controlLeaf = try authority.leaf(node: controlID, role: .nodeAgentClient, lifetime: 600, now: now)
        let workerLeaf = try authority.leaf(node: workerID, role: .nodeAgentServer, lifetime: 600, now: now)
        let trust = try ClusterCertificateTrustBundle(clusterID: cluster, activeGeneration: generation, authorities: [authority.authority])
        let timestamp = try ClusterEnrolledLinkHandshake.milliseconds()
        control = try ClusterNodeAgentTransportSecurityAdapter(
            side: .client, clusterID: cluster, localNodeID: controlID, peerNodeID: workerID, peerGeneration: generation,
            localIdentity: controlLeaf.handle, trustBundle: trust, nowMilliseconds: timestamp
        )
        worker = try ClusterNodeAgentTransportSecurityAdapter(
            side: .server, clusterID: cluster, localNodeID: workerID, peerNodeID: controlID, peerGeneration: generation,
            localIdentity: workerLeaf.handle, trustBundle: trust, nowMilliseconds: timestamp
        )
        let capacity = try SchedulerNodeCapacitySnapshot(
            nodeID: workerUUID, capacity: ResourceVector(["cpu": 4, "memory": 4_294_967_296]),
            generation: 1, observedAt: observed
        )
        let pressure = try SchedulerHostPressureRecord(
            nodeID: workerUUID, posture: SchedulerHostPosture(), generation: 1,
            observedAt: observed, evidenceDigest: String(repeating: "d", count: 64),
            policyState: SchedulerHostPressurePolicyState(
                version: SchedulerHostPressurePolicyState.currentVersion, reasonCodes: [.allowed],
                nextHysteresisState: SchedulerHostPressureHysteresisState(
                    posture: .allowed, consecutiveClearObservations: 0, version: SchedulerHostPressurePolicyState.currentVersion
                )
            )
        )
        report = try ClusterNodeCapacityReport(capacity: capacity, pressure: pressure)
    }
}
