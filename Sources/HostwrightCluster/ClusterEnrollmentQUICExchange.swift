import Foundation
import HostwrightControlPlane
import HostwrightCore
import HostwrightState
import Network

package enum ClusterEnrollmentWireError: Error, Equatable, Sendable {
    case wrongInvitation, invalidMessage
}

/// This entry point consumes a local reservation on the control Mac or installs a joined worker on the worker Mac.
package enum ClusterEnrollmentQUICExchange {
    package static func dial(
        invitation: ClusterEnrollmentInvitation, authority: ClusterEnrollmentAuthority,
        handshakeTimeout: Duration = .seconds(10), auditRecorder: (any ControlSecurityAuditRecording)? = nil
    ) async throws {
        let receiptOnly = try authority.receiptOnlyDial(invitation)
        let identity = try authority.controlClientIdentity()
        let link = try await ClusterEnrollmentQUICLink.connect(
            invitation: invitation, controlIdentity: identity, handshakeTimeout: handshakeTimeout, receiptOnly: receiptOnly
        )
        defer { link.cancel() }
        try await withQUICTimeout(exchangeTimeout) {
            try await exchangeAsControl(over: link, authority: authority, auditRecorder: auditRecorder)
        }
    }

    package static func join(
        using token: ClusterEnrollmentToken, policy: ClusterNodeListenerPolicy, installation: ClusterWorkerEnrollmentInstallation,
        requestDeadline: ContinuousClock.Instant? = nil, receiptOnly: Bool = false,
        auditRecorder: (any ControlSecurityAuditRecording)? = nil
    ) async throws -> ClusterWorkerEnrollmentReceipt {
        _ = try workerBudget(for: token, receiptOnly: receiptOnly, requestDeadline: requestDeadline)
        if let receipt = try installation.installedReceipt(for: token, receiptOnly: receiptOnly) {
            _ = try workerBudget(for: token, receiptOnly: receiptOnly, requestDeadline: requestDeadline)
            return receipt
        }
        let endpoint = try ClusterEnrollmentAddress(token.invitation.nodeAddress)
        guard endpoint.port == policy.port else { throw ClusterQUICLinkError.invalidEndpoint }
        _ = try policy.resolvedBindInterface()
        _ = try workerBudget(for: token, receiptOnly: receiptOnly, requestDeadline: requestDeadline)
        let requests = try installation.prepare(for: token, receiptOnly: receiptOnly)
        let listenerBudget = try workerBudget(for: token, receiptOnly: receiptOnly, requestDeadline: requestDeadline)
        let listener = try await withQUICTimeout(listenerBudget) {
            try await ClusterEnrollmentQUICListener.listen(policy: policy, invitation: token.invitation, receiptOnly: receiptOnly)
        }
        let receipt: ClusterWorkerEnrollmentReceipt
        do {
            let budget = try workerBudget(for: token, receiptOnly: receiptOnly, requestDeadline: requestDeadline)
            receipt = try await withQUICTimeout(budget) {
                var links = listener.links.makeAsyncIterator()
                while let link = await links.next() {
                    defer { link.cancel() }
                    do {
                        return try await withQUICTimeout(exchangeTimeout) {
                            try await exchangeAsWorker(over: link, token: token, requests: requests, installation: installation,
                                                       auditRecorder: auditRecorder)
                        }
                    } catch {
                        try Task.checkCancellation()
                        guard canRetryWorkerExchange(error) else { throw error }
                        // A validated receipt is committed by control before it can be installed locally.
                        if let receipt = try installation.installedReceipt(for: token, receiptOnly: receiptOnly) {
                            _ = try workerBudget(for: token, receiptOnly: receiptOnly, requestDeadline: requestDeadline)
                            return receipt
                        }
                    }
                }
                throw ClusterQUICLinkError.closed
            }
        } catch {
            await listener.shutdown()
            throw error
        }
        await listener.shutdown()
        return receipt
    }

    private static func workerBudget(
        for token: ClusterEnrollmentToken, receiptOnly: Bool, requestDeadline: ContinuousClock.Instant?
    ) throws -> Duration {
        try Task.checkCancellation()
        let now = Date()
        try token.validate(at: now, receiptOnly: receiptOnly)
        let timestamp = try ClusterEnrollmentToken.milliseconds(now)
        let expires = receiptOnly ? token.invitation.dialRetryExpiresAtMilliseconds : token.invitation.expiresAtMilliseconds
        let remaining = Duration.milliseconds(expires - timestamp)
        let tokenLifetime = receiptOnly ? min(remaining, .seconds(60)) : remaining
        let budget = requestDeadline.map { min(tokenLifetime, ContinuousClock.now.duration(to: $0)) } ?? tokenLifetime
        guard budget > .zero else { throw ClusterQUICLinkError.timedOut }
        return budget
    }

    private static let exchangeTimeout: Duration = .seconds(8)
    private static let acknowledgement = Data([1])

    private static func canRetryWorkerExchange(_ error: Error) -> Bool {
        switch error {
        case ClusterQUICLinkError.closed, ClusterQUICLinkError.timedOut, ClusterQUICLinkError.unexpectedRead,
             is CancellationError, is NWError:
            return true
        default:
            return false
        }
    }

    static func enrollmentOperation(for invitation: ClusterEnrollmentInvitation) throws -> UUID {
        let inviteScope = [invitation.clusterUUID, invitation.workerNodeUUID, invitation.tokenID]
            .map { $0.uuidString.lowercased() }.joined(separator: "/")
        guard let operation = UUID(uuidString: HostwrightResourceUUID.legacy(kind: "cluster-enrollment-audit", identifier: inviteScope)) else {
            throw ClusterEnrollmentWireError.invalidMessage
        }
        return operation
    }

    static func enrollmentAuditRequest(
        invitation: ClusterEnrollmentInvitation, offer: Offer, challenge: Challenge
    ) throws -> ClusterExecutionWireAudit.Request {
        let operation = try enrollmentOperation(for: invitation)
        let attemptDigest = ClusterEnrollmentToken.digest(challenge.nonce)
        guard let attempt = UUID(uuidString: HostwrightResourceUUID.legacy(kind: "cluster-enrollment-attempt", identifier: attemptDigest)) else {
            throw ClusterEnrollmentWireError.invalidMessage
        }
        let operationName = invitation.isRejoin ? "rejoin" : "join"
        return .init(scope: .link, operation: operation, request: attempt, worker: invitation.workerNodeUUID,
                     planSHA256: nil, command: "\(operationName)-\(challenge.mode.rawValue)",
                     payload: try ControlPlaneCanonicalJSON.encode(offer))
    }

    static func recordMembershipReceipt(
        _ receipt: ClusterWorkerEnrollmentReceipt, invitation: ClusterEnrollmentInvitation,
        attempt: ClusterExecutionWireAudit.Request, audit: ClusterExecutionWireAudit?
    ) throws {
        guard let audit else { return }
        let operation = try invitation.membershipOperationUUID(epoch: receipt.membershipEpoch)
        let request = ClusterExecutionWireAudit.Request(scope: .link, operation: operation, request: attempt.request,
            worker: invitation.workerNodeUUID, planSHA256: nil, command: "enrollment-receipt",
            payload: try ControlPlaneCanonicalJSON.encode(receipt))
        try audit.record(request, outcome: audit.side == .worker ? "installed" : "acknowledged")
    }

    static func exchangeAsControl(
        over link: ClusterEnrollmentQUICLink, authority: ClusterEnrollmentAuthority,
        auditRecorder: (any ControlSecurityAuditRecording)? = nil
    ) async throws {
        let invitation = link.invitation
        guard case .worker(let worker) = link.peer, worker.workerNodeUUID == invitation.workerNodeUUID else {
            throw ClusterEnrollmentWireError.wrongInvitation
        }
        let operation = try link.wireOperation()
        let stream = try await link.acceptWorkerStream()
        defer { stream.cancel() }
        let offer = try await Offer.receive(from: stream, operation: operation)
        try offer.requireInvitation(invitation)
        _ = try offer.requests.validatedPublicKeys(for: invitation)
        let nonce = try authority.makeChallenge()
        let context = try offer.requests.proofContext(channelBinding: link.channelBinding, challenge: nonce)
        var issueProof: Data?
        if !link.receiptOnly {
            do { issueProof = try authority.pendingEnrollmentProof(for: invitation, context: context) }
            catch ClusterEnrollmentStateError.unavailableInvitation {}
        }
        let challenge: Challenge
        if let issueProof {
            challenge = Challenge(tokenID: invitation.tokenID, nonce: nonce, mode: .issue, controlProof: issueProof)
        } else {
            // Only an exact, current receipt lets a used invitation enter recovery.
            try authority.requireRecoverableReceipt(for: invitation)
            challenge = Challenge(tokenID: invitation.tokenID, nonce: nonce, mode: .recover, controlProof: nil)
        }
        let audit = auditRecorder.map {
            ClusterExecutionWireAudit(recorder: $0, subject: invitation.controlNodeUUID.uuidString.lowercased(), side: .control)
        }
        let request = try enrollmentAuditRequest(invitation: invitation, offer: offer, challenge: challenge)
        try await ClusterExecutionWireAudit.run(audit, request: request, beginning: "issued") {
            try await challenge.send(to: stream, operation: operation)
            let proof = try await Proof.receive(from: stream, operation: operation)
            try proof.requireChallenge(challenge)
            try Task.checkCancellation()
            let receipt: ClusterWorkerEnrollmentReceipt
            switch challenge.mode {
            case .issue:
                guard let tokenMAC = proof.tokenMAC else { throw ClusterEnrollmentWireError.invalidMessage }
                receipt = try authority.enrollWorkerWithReceipt(
                    tokenID: invitation.tokenID, proof: tokenMAC, requests: offer.requests,
                    channelBinding: link.channelBinding, challenge: nonce
                )
            case .recover:
                guard let keyProof = proof.keyProof else { throw ClusterEnrollmentWireError.invalidMessage }
                receipt = try authority.recoverReceipt(for: invitation, requests: offer.requests, context: context, proof: keyProof)
            }
            try await Receipt(tokenID: invitation.tokenID, value: receipt).send(to: stream, operation: operation)
            guard try await ClusterHandshakeFrame.receive(from: stream, operation: operation, limit: 1) == acknowledgement,
                  try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else {
                throw ClusterEnrollmentWireError.invalidMessage
            }
            try recordMembershipReceipt(receipt, invitation: invitation, attempt: request, audit: audit)
            try await stream.finishSending()
        } outcome: { _ in "acknowledged" }
        await link.waitForShutdown()
    }

    static func exchangeAsWorker(
        over link: ClusterEnrollmentQUICLink, token: ClusterEnrollmentToken, requests: ClusterWorkerCertificateRequests,
        installation: ClusterWorkerEnrollmentInstallation, auditRecorder: (any ControlSecurityAuditRecording)? = nil
    ) async throws -> ClusterWorkerEnrollmentReceipt {
        let invitation = token.invitation
        guard link.invitation == invitation, case .control(let control) = link.peer else {
            throw ClusterEnrollmentWireError.wrongInvitation
        }
        let operation = try link.wireOperation()
        let stream = try await link.openWorkerStream()
        defer { stream.cancel() }
        let offer = Offer(invitation: invitation, requests: requests)
        try await offer.send(to: stream, operation: operation)
        let challenge = try await Challenge.receive(from: stream, operation: operation)
        try challenge.requireInvitation(invitation)
        let context = try requests.proofContext(channelBinding: link.channelBinding, challenge: challenge.nonce)
        let proof: Proof
        switch challenge.mode {
        case .issue:
            guard !link.receiptOnly, let controlProof = challenge.controlProof else {
                throw ClusterEnrollmentWireError.invalidMessage
            }
            try token.verify(proof: controlProof, by: .control, context: context)
            let mac = try token.proof(by: .worker, context: context)
            proof = Proof(tokenID: invitation.tokenID, mode: .issue, tokenMAC: mac, keyProof: nil)
        case .recover:
            let keyProof = try installation.receiptRecoveryProof(for: token, context: context, receiptOnly: link.receiptOnly)
            proof = Proof(tokenID: invitation.tokenID, mode: .recover, tokenMAC: nil, keyProof: keyProof)
        }
        let audit = auditRecorder.map {
            ClusterExecutionWireAudit(recorder: $0, subject: invitation.controlNodeUUID.uuidString.lowercased(), side: .worker)
        }
        let request = try enrollmentAuditRequest(invitation: invitation, offer: offer, challenge: challenge)
        let receipt = try await ClusterExecutionWireAudit.run(audit, request: request, beginning: "accepted") {
            try await proof.send(to: stream, operation: operation)
            let receipt = try await Receipt.receive(from: stream, operation: operation)
            guard receipt.tokenID == invitation.tokenID else { throw ClusterEnrollmentWireError.wrongInvitation }
            try Task.checkCancellation()
            try installation.install(
                receipt.value, for: token, matching: requests, authenticatedControl: control, receiptOnly: link.receiptOnly
            )
            try recordMembershipReceipt(receipt.value, invitation: invitation, attempt: request, audit: audit)
            return receipt
        } outcome: { _ in "installed" }
        try await ClusterHandshakeFrame.send(acknowledgement, operation: operation, to: stream, limit: 1)
        try await stream.finishSending()
        guard try await stream.receiveFrame(maximumPayloadBytes: 1) == nil else {
            throw ClusterEnrollmentWireError.invalidMessage
        }
        try await stream.shutdown()
        return receipt.value
    }

    enum Mode: String, Codable, Sendable {
        case issue, recover
    }

    struct Offer: EnrollmentWireMessage {
        static let label = "hostwright-cluster-enrollment-offer-v1"
        static let maximumBytes = 8 * 1_024
        let protocolLabel: String
        let tokenID: UUID
        let workerNodeUUID: UUID
        let requests: ClusterWorkerCertificateRequests

        init(invitation: ClusterEnrollmentInvitation, requests: ClusterWorkerCertificateRequests) {
            protocolLabel = Self.label
            tokenID = invitation.tokenID
            workerNodeUUID = invitation.workerNodeUUID
            self.requests = requests
        }

        func requireInvitation(_ invitation: ClusterEnrollmentInvitation) throws {
            guard tokenID == invitation.tokenID, workerNodeUUID == invitation.workerNodeUUID else {
                throw ClusterEnrollmentWireError.wrongInvitation
            }
        }
    }

    struct Challenge: EnrollmentWireMessage {
        static let label = "hostwright-cluster-enrollment-challenge-v1"
        static let maximumBytes = 512
        let protocolLabel: String
        let tokenID: UUID
        let nonce: Data
        let mode: Mode
        let controlProof: Data?

        init(tokenID: UUID, nonce: Data, mode: Mode, controlProof: Data?) {
            protocolLabel = Self.label
            self.tokenID = tokenID
            self.nonce = nonce
            self.mode = mode
            self.controlProof = controlProof
        }

        func requireInvitation(_ invitation: ClusterEnrollmentInvitation) throws {
            guard tokenID == invitation.tokenID else { throw ClusterEnrollmentWireError.wrongInvitation }
            guard nonce.count == 32, mode == .issue ? controlProof?.count == 32 : controlProof == nil else {
                throw ClusterEnrollmentWireError.invalidMessage
            }
        }
    }

    struct Proof: EnrollmentWireMessage {
        static let label = "hostwright-cluster-enrollment-worker-proof-v1"
        static let maximumBytes = 512
        let protocolLabel: String
        let tokenID: UUID
        let mode: Mode
        let tokenMAC: Data?
        let keyProof: ClusterEnrollmentRecoveryProof?

        init(tokenID: UUID, mode: Mode, tokenMAC: Data?, keyProof: ClusterEnrollmentRecoveryProof?) {
            protocolLabel = Self.label
            self.tokenID = tokenID
            self.mode = mode
            self.tokenMAC = tokenMAC
            self.keyProof = keyProof
        }

        func requireChallenge(_ challenge: Challenge) throws {
            guard tokenID == challenge.tokenID else { throw ClusterEnrollmentWireError.wrongInvitation }
            guard mode == challenge.mode else { throw ClusterEnrollmentWireError.invalidMessage }
            switch mode {
            case .issue:
                guard tokenMAC?.count == 32, keyProof == nil else { throw ClusterEnrollmentWireError.invalidMessage }
            case .recover:
                guard tokenMAC == nil, keyProof != nil else { throw ClusterEnrollmentWireError.invalidMessage }
            }
        }
    }

    struct Receipt: EnrollmentWireMessage {
        static let label = "hostwright-cluster-enrollment-receipt-v1"
        static let maximumBytes = ClusterQUICStream.maximumChunkBytes
        let protocolLabel: String
        let tokenID: UUID
        let value: ClusterWorkerEnrollmentReceipt

        init(tokenID: UUID, value: ClusterWorkerEnrollmentReceipt) {
            protocolLabel = Self.label
            self.tokenID = tokenID
            self.value = value
        }
    }
}

protocol EnrollmentWireMessage: Codable, Sendable {
    static var label: String { get }
    static var maximumBytes: Int { get }
    var protocolLabel: String { get }
}

extension EnrollmentWireMessage {
    func send(to stream: ClusterQUICStream, operation: UUID?) async throws {
        try await ClusterHandshakeFrame.send(ControlPlaneCanonicalJSON.encode(self), operation: operation, to: stream, limit: Self.maximumBytes)
    }

    static func receive(from stream: ClusterQUICStream, operation: UUID?) async throws -> Self {
        guard let data = try await ClusterHandshakeFrame.receive(from: stream, operation: operation, limit: maximumBytes) else {
            throw ClusterQUICLinkError.closed
        }
        return try decode(data)
    }

    static func decode(_ data: Data) throws -> Self {
        guard (1...maximumBytes).contains(data.count), let value = try? JSONDecoder().decode(Self.self, from: data),
              value.protocolLabel == label, try ControlPlaneCanonicalJSON.encode(value) == data else {
            throw ClusterEnrollmentWireError.invalidMessage
        }
        return value
    }
}
