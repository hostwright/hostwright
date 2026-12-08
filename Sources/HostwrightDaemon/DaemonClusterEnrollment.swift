import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightControlPlane
import HostwrightControlTransport
import HostwrightCore
import HostwrightDaemonCore
import HostwrightState
@preconcurrency import Security

enum DaemonClusterEnrollment {
    actor ListenerHandoff {
        struct ServingReservation: Sendable {
            fileprivate let handoff: ListenerHandoff
            fileprivate let id: UUID

            func cancelWhenRejoinStarts(_ cancel: @escaping @Sendable () -> Void) async {
                await handoff.registerStop(cancel, id: id)
            }
        }

        private var occupied = false
        private var rejoinWaiting = false
        private var servingID: UUID?
        private var stopServing: (@Sendable () -> Void)?

        func withPort<Result: Sendable>(
            _ operation: @Sendable () async throws -> Result
        ) async rethrows -> Result? {
            guard !occupied, !rejoinWaiting else { return nil }
            occupied = true
            defer { occupied = false }
            return try await operation()
        }

        func withServing(
            _ operation: @Sendable (ServingReservation) async throws -> Void
        ) async rethrows {
            guard !occupied, !rejoinWaiting else { return }
            let id = UUID()
            occupied = true
            servingID = id
            defer {
                stopServing = nil
                servingID = nil
                occupied = false
            }
            try await operation(ServingReservation(handoff: self, id: id))
        }

        func withRejoinPort<Result: Sendable>(
            until deadline: ContinuousClock.Instant, _ operation: @Sendable () async throws -> Result
        ) async throws -> Result? {
            try Task.checkCancellation()
            guard !rejoinWaiting, !occupied || servingID != nil else { return nil }
            rejoinWaiting = true
            defer { rejoinWaiting = false }
            stopServing?()
            while occupied {
                guard ContinuousClock.now < deadline else { throw ControlTransportError.deadlineExceeded }
                try await Task.sleep(for: .milliseconds(50))
            }
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw ControlTransportError.deadlineExceeded }
            occupied = true
            defer { occupied = false }
            return try await operation()
        }

        private func registerStop(_ stop: @escaping @Sendable () -> Void, id: UUID) {
            guard servingID == id else { return }
            if rejoinWaiting { stop() }
            else { stopServing = stop }
        }
    }

    struct Worker: Sendable {
        let policy: ClusterNodeListenerPolicy
        let installation: ClusterWorkerEnrollmentInstallation
        let auditRecorder: (any ControlSecurityAuditRecording)?
        private let handoff = ListenerHandoff()

        init(policy: ClusterNodeListenerPolicy, installation: ClusterWorkerEnrollmentInstallation,
             auditRecorder: (any ControlSecurityAuditRecording)?) {
            self.policy = policy
            self.installation = installation
            self.auditRecorder = auditRecorder
        }

        func join(invitation: Data, rejoin: Bool, deadline: ControlTransportDeadline) async throws -> ClusterWorkerJoinResult {
            let requestDeadline = try ContinuousClock.now.advanced(by: .seconds(deadline.remainingTimeInterval()))
            let now = Date()
            let token = try ClusterEnrollmentToken(standardInput: invitation, now: now, recoverExpiredRejoin: rejoin)
            guard token.invitation.isRejoin == rejoin else {
                throw HostwrightDiagnostic(code: .daemonDenied, message: "The invitation does not match the requested enrollment mode.")
            }
            let receiptOnly = try ClusterEnrollmentToken.milliseconds(now) >= token.invitation.expiresAtMilliseconds
            let receipt: ClusterWorkerEnrollmentReceipt
            if let installed = try installation.installedReceipt(for: token, now: now, receiptOnly: receiptOnly) {
                receipt = installed
            } else {
                let exchange: @Sendable () async throws -> ClusterWorkerEnrollmentReceipt = {
                    try await ClusterEnrollmentQUICExchange.join(
                        using: token, policy: policy, installation: installation, requestDeadline: requestDeadline,
                        receiptOnly: receiptOnly, auditRecorder: auditRecorder
                    )
                }
                let joined: ClusterWorkerEnrollmentReceipt?
                if rejoin {
                    try installation.requireRejoinInvitation(token, receiptOnly: receiptOnly)
                    joined = try await handoff.withRejoinPort(
                        until: min(requestDeadline, ContinuousClock.now + .seconds(10)), exchange
                    )
                } else {
                    joined = try await handoff.withPort(exchange)
                }
                guard let completed = try joined ?? installation.installedReceipt(for: token, receiptOnly: receiptOnly) else {
                    throw HostwrightDiagnostic(code: .daemonDenied, message: "The worker enrollment listener is busy. Try again.")
                }
                receipt = completed
            }
            return ClusterWorkerJoinResult(
                clusterUUID: token.invitation.clusterUUID, nodeUUID: token.invitation.workerNodeUUID,
                nodeName: token.invitation.nodeName, membershipEpoch: receipt.membershipEpoch
            )
        }

        func withServingListener(
            _ operation: @Sendable (ListenerHandoff.ServingReservation) async throws -> Void
        ) async rethrows {
            try await handoff.withServing(operation)
        }
    }

    static func worker(
        configuration: DaemonConfiguration, store: SQLiteStateStore, keychain: SecKeychain?,
        auditRecorder: (any ControlSecurityAuditRecording)?
    ) -> Worker? {
        guard configuration.role == .worker, let policy = configuration.clusterListenerPolicy else { return nil }
        let installation = keychain.map { ClusterWorkerEnrollmentInstallation(store: store, keychain: $0) }
            ?? ClusterWorkerEnrollmentInstallation(store: store)
        return Worker(policy: policy, installation: installation, auditRecorder: auditRecorder)
    }

    static func poll(_ authority: ClusterEnrollmentAuthority, auditRecorder: any ControlSecurityAuditRecording) async {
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
                                    invitation: invitation, authority: authority, handshakeTimeout: .seconds(3), auditRecorder: auditRecorder
                                )
                                return invitation
                            } catch { return nil }
                        }
                    }
                    for await result in group {
                        if let result { acknowledged[result.tokenID] = result.dialRetryExpiresAtMilliseconds }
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
