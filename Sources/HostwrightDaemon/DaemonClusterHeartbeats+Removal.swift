import Foundation
import HostwrightCluster
import HostwrightControlPlane
import HostwrightState

extension DaemonClusterHeartbeats {
    static func deliverRevokedRemoval(
        _ intent: ClusterWorkerRemovalIntent, enrollment: ClusterEnrollmentAuthority,
        repository: ClusterWorkerRemovalRepository, endpoints: ClusterWorkerEndpointRepository,
        runReferences: [ClusterRunRemovalProof.Reference] = [],
        commitRunProof: (@Sendable (ClusterRunRemovalProof, String) throws -> Void)? = nil,
        auditRecorder: (any ControlSecurityAuditRecording)? = nil
    ) async throws {
        guard try repository.removal(for: intent.workerUUID) == intent,
              let authority = try repository.controlAuthority(), authority.clusterUUID == intent.clusterUUID,
              authority.controlNodeUUID == intent.controlNodeUUID, authority.membershipEpoch >= intent.revokedEpoch,
              authority.authorityGeneration == intent.authorityGeneration, authority.authoritySHA256 == intent.authoritySHA256,
              let target = try endpoints.revokedEndpoint(for: intent) else { throw ClusterEnrolledLinkError.unauthorizedPeer }
        var fingerprints = [target.serverSHA256]
        if let alternate = intent.rotation?.leaves.serverSHA256, alternate != target.serverSHA256 {
            fingerprints.append(alternate)
        }
        let handoffDeadline = ContinuousClock.now + .seconds(6)
        var failure: any Error = ClusterEnrolledLinkError.unauthorizedPeer
        repeat {
            for serverSHA256 in fingerprints {
                try Task.checkCancellation()
                do {
                    let endpoint = ClusterWorkerEndpointRepository.Endpoint(
                        nodeUUID: target.nodeUUID, address: target.address, serverSHA256: serverSHA256
                    )
                    let (link, identity) = try await connectPinned(endpoint, authority: authority, enrollment: enrollment)
                    defer { link.cancel() }
                    guard try repository.controlAuthority() == authority,
                          try repository.removal(for: intent.workerUUID) == intent else {
                        throw ClusterEnrolledLinkError.unauthorizedPeer
                    }
                    try await ClusterEnrolledHeartbeat.deliverRevokedRemoval(intent, on: link, controlIdentity: identity,
                        timeout: commitRunProof == nil ? .seconds(4) : .seconds(90), runReferences: runReferences, commitRunProof: commitRunProof,
                        recorder: auditRecorder)
                    return
                } catch {
                    failure = error
                }
            }
            // Rotation may be draining the old listener before rebinding the same UDP port.
            guard intent.rotation != nil, ContinuousClock.now < handoffDeadline else { break }
            try await Task.sleep(for: .milliseconds(500))
        } while ContinuousClock.now < handoffDeadline
        throw failure
    }
}
