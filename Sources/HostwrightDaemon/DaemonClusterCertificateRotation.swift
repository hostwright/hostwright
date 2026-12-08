import Foundation
import HostwrightCluster
import HostwrightControlPlane
import HostwrightState

struct DaemonClusterCertificateRotation: Sendable {
    let authority: ClusterControlCertificateRotation
    let repository: ClusterCertificateRotationRepository
    let auditRecorder: any ControlSecurityAuditRecording

    private static let timeout = Duration.seconds(6)

    func requestIfDue(on session: ClusterEnrolledHeartbeat.ControlSession) async throws {
        let now = try ClusterEnrollmentToken.milliseconds(Date())
        guard let expiry = Int64(exactly: session.worker.notValidAfterMilliseconds), expiry > now,
              expiry - now <= ClusterCertificateRotationRepository.renewalWindowMilliseconds else { return }
        let request = try await session.prepareRotation(timeout: Self.timeout, recorder: auditRecorder)
        try Task.checkCancellation()
        let certificates = try authority.issue(request, authenticatedWorker: session.worker)
        try await session.stageRotation(certificates, rotationUUID: request.rotationUUID, timeout: Self.timeout, recorder: auditRecorder)
    }

    func candidate(for node: UUID) throws -> ClusterCertificateRotationRepository.ControlRotationCandidate {
        try repository.controlRotationCandidate(nodeUUID: node, nowMilliseconds: ClusterEnrollmentToken.milliseconds(Date()))
    }

    func confirm(
        _ candidate: ClusterCertificateRotationRepository.ControlRotationCandidate,
        at target: ClusterWorkerEndpointRepository.Endpoint, control: ClusterWorkerRemovalAuthority,
        enrollment: ClusterEnrollmentAuthority, afterPublish: @escaping @Sendable () -> Void
    ) async throws {
        let scope = candidate.scope
        guard scope.clusterUUID == control.clusterUUID, scope.controlNodeUUID == control.controlNodeUUID,
              scope.nodeUUID == target.nodeUUID, scope.generation == control.authorityGeneration,
              scope.authoritySHA256 == control.authoritySHA256,
              let epoch = UInt64(exactly: control.membershipEpoch) else {
            throw ClusterEnrolledLinkError.unauthorizedPeer
        }
        let proof = ClusterWorkerEndpointRepository.Endpoint(
            nodeUUID: target.nodeUUID, address: target.address, serverSHA256: candidate.serverSHA256
        )
        let (link, identity) = try await DaemonClusterHeartbeats.connectPinned(proof, authority: control, enrollment: enrollment)
        try await ClusterEnrolledHeartbeat.confirmRotation(
            candidate.rotationUUID, on: link, controlIdentity: identity, membershipEpoch: ClusterMembershipEpoch(epoch),
            timeout: Self.timeout, recorder: auditRecorder
        ) { peer in
            try authority.publish(rotationUUID: candidate.rotationUUID, authenticatedWorker: peer)
            afterPublish()
        }
    }
}
