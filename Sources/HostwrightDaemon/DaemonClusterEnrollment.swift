import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightControlTransport
import HostwrightCore
import HostwrightDaemonCore
import HostwrightState
@preconcurrency import Security

enum DaemonClusterEnrollment {
    actor ListenerHandoff {
        private var occupied = false

        func withPort<Result: Sendable>(
            _ operation: @Sendable () async throws -> Result
        ) async rethrows -> Result? {
            guard !occupied else { return nil }
            occupied = true
            defer { occupied = false }
            return try await operation()
        }
    }

    struct Worker: Sendable {
        let policy: ClusterNodeListenerPolicy
        let installation: ClusterWorkerEnrollmentInstallation
        private let handoff = ListenerHandoff()

        init(policy: ClusterNodeListenerPolicy, installation: ClusterWorkerEnrollmentInstallation) {
            self.policy = policy
            self.installation = installation
        }

        func join(invitation: Data, deadline: ControlTransportDeadline) async throws -> ClusterWorkerJoinResult {
            let requestDeadline = try ContinuousClock.now.advanced(by: .seconds(deadline.remainingTimeInterval()))
            let token = try ClusterEnrollmentToken(standardInput: invitation)
            let joined = try await withListenerPort {
                try await ClusterEnrollmentQUICExchange.join(
                    using: token, policy: policy, installation: installation, requestDeadline: requestDeadline
                )
            }
            guard let receipt = try joined ?? installation.installedReceipt(for: token) else {
                throw HostwrightDiagnostic(code: .daemonDenied, message: "The worker enrollment listener is busy. Try again.")
            }
            return ClusterWorkerJoinResult(
                clusterUUID: token.invitation.clusterUUID, nodeUUID: token.invitation.workerNodeUUID,
                nodeName: token.invitation.nodeName, membershipEpoch: receipt.membershipEpoch
            )
        }

        func withListenerPort<Result: Sendable>(
            _ operation: @Sendable () async throws -> Result
        ) async rethrows -> Result? {
            try await handoff.withPort(operation)
        }
    }

    static func worker(
        configuration: DaemonConfiguration, store: SQLiteStateStore, keychain: SecKeychain?
    ) -> Worker? {
        guard configuration.role == .worker, let policy = configuration.clusterListenerPolicy else { return nil }
        let installation = keychain.map { ClusterWorkerEnrollmentInstallation(store: store, keychain: $0) }
            ?? ClusterWorkerEnrollmentInstallation(store: store)
        return Worker(policy: policy, installation: installation)
    }

    static func poll(_ authority: ClusterEnrollmentAuthority) async {
        var acknowledged: [UUID: Int64] = [:]
        var cursor: UUID?
        let clock = ContinuousClock()
        var nextPrune = clock.now
        while !Task.isCancelled {
            if clock.now >= nextPrune {
                try? authority.pruneExpired()
                nextPrune = clock.now + .seconds(60)
            }
            do {
                let now = try ClusterEnrollmentToken.milliseconds(Date())
                acknowledged = acknowledged.filter { $0.value > now }
                let invitations = try authority.invitationsForDial(after: cursor, excluding: Set(acknowledged.keys))
                cursor = invitations.count == 8 ? invitations.last?.tokenID : nil
                await withTaskGroup(of: ClusterEnrollmentInvitation?.self) { group in
                    for invitation in invitations {
                        group.addTask {
                            do {
                                try await ClusterEnrollmentQUICExchange.dial(
                                    invitation: invitation, authority: authority, handshakeTimeout: .seconds(3)
                                )
                                return invitation
                            } catch { return nil }
                        }
                    }
                    for await result in group {
                        if let result { acknowledged[result.tokenID] = result.expiresAtMilliseconds }
                    }
                }
                if acknowledged.count > 512 {
                    let earliest = acknowledged.sorted { $0.value < $1.value }.prefix(acknowledged.count - 512)
                    for record in earliest { acknowledged.removeValue(forKey: record.key) }
                }
            } catch is CancellationError {
                return
            } catch {}
            do { try await Task.sleep(for: .seconds(3)) }
            catch { return }
        }
    }
}
