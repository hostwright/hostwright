import Foundation
import Network
import XCTest

@testable import HostwrightCluster
import HostwrightClusterTestSupport
import HostwrightControlPlane
import HostwrightCore
import HostwrightScheduler
import HostwrightState

final class ClusterEnrolledHeartbeatInMemoryTests: XCTestCase {
    private let timeout: Duration = .seconds(5)

    func testGenerationReplyBindsAnEmptyResultToItsRequestAndOperation() throws {
        let request = ClusterWorkerGenerationRequest(targetNodeUUID: UUID(), projectUUID: UUID(), clusterOperationUUID: UUID())
        let expected = ClusterWorkerGenerationWire.Reply(requestUUID: request.requestUUID,
            clusterOperationUUID: request.clusterOperationUUID, report: nil)
        let encoded = try ControlPlaneCanonicalJSON.encode(expected)
        let decoded = try JSONDecoder().decode(ClusterWorkerGenerationWire.Reply.self, from: encoded)
        XCTAssertNoThrow(try decoded.validate(for: request))
        let wrongOperation = ClusterWorkerGenerationWire.Reply(requestUUID: request.requestUUID,
            clusterOperationUUID: UUID(), report: nil)
        XCTAssertThrowsError(try wrongOperation.validate(for: request)) {
            XCTAssertEqual($0 as? ClusterEnrolledLinkError, .invalidHandshake)
        }
    }

    func testReadinessAcknowledgmentCarriesTheLifecycleOperation() throws {
        let digest = String(repeating: "a", count: 64)
        let binding = try ClusterAssignmentBinding(assignmentUUID: UUID(), projectUUID: UUID(), generation: 1,
            fencingToken: UUID(), manifestSHA256: digest, placementMapSHA256: digest, nodePlanSHA256: digest)
        let request = ClusterWorkerReadinessDelivery(targetNodeUUID: UUID(), operationUUID: UUID(), binding: binding, facts: [])
        let data = try ControlPlaneCanonicalJSON.encode(ClusterWorkerReadinessWire.Acknowledgment(request))
        XCTAssertEqual(try JSONDecoder().decode([String: UUID].self, from: data), [
            "requestUUID": request.requestUUID,
            "clusterOperationUUID": request.operationUUID,
        ])
    }

    func testReadinessCollectionRejectsAnEnvelopeFromAnotherOperation() throws {
        let node = UUID()
        let digest = String(repeating: "a", count: 64)
        let binding = try ClusterAssignmentBinding(assignmentUUID: UUID(), projectUUID: UUID(), generation: 1,
            fencingToken: UUID(), manifestSHA256: digest, placementMapSHA256: digest, nodePlanSHA256: digest)
        let target = try ClusterDependencyTarget(projectUUID: binding.projectUUID, nodeUUID: node, placementID: UUID(),
            placementEpoch: 1, assignmentGeneration: binding.generation)
        let request = ClusterWorkerReadinessCollection(targetNodeUUID: node, operationUUID: UUID(), binding: binding, targets: [target])
        let fact = ClusterDependencyFact(clusterOperationUUID: request.operationUUID, target: target, sequence: 1,
            state: .ready, observedAtMilliseconds: 1, resourceUUID: UUID(), restartVerified: nil)
        let valid = ClusterWorkerReadinessCollectionWire.Reply(requestUUID: request.requestUUID,
            clusterOperationUUID: request.operationUUID, facts: [fact])
        let data = try ControlPlaneCanonicalJSON.encode(valid)
        let decoded = try JSONDecoder().decode(ClusterWorkerReadinessCollectionWire.Reply.self, from: data)
        XCTAssertNoThrow(try decoded.validate(for: request))
        let wrong = ClusterWorkerReadinessCollectionWire.Reply(requestUUID: request.requestUUID,
            clusterOperationUUID: UUID(), facts: [fact])
        XCTAssertThrowsError(try wrong.validate(for: request)) {
            XCTAssertEqual($0 as? ClusterEnrolledLinkError, .invalidHandshake)
        }
    }

    func testPlanRefusalRejectsTheRightRequestWithTheWrongOperation() throws {
        let node = UUID()
        let digest = String(repeating: "a", count: 64)
        let binding = try ClusterAssignmentBinding(assignmentUUID: UUID(), projectUUID: UUID(), generation: 1,
            fencingToken: UUID(), manifestSHA256: digest, placementMapSHA256: digest, nodePlanSHA256: digest)
        let request = try ClusterWorkerPlanSliceRequest(targetNodeUUID: node, operationUUID: UUID(), binding: binding,
            command: .up, timeoutSeconds: 30, parallelism: 1, assignmentGenerations: [node: 1])
        let reply = ClusterWorkerPlanSliceWire.Reply(requestUUID: request.requestUUID, clusterOperationUUID: UUID(),
            nodePlanSHA256: nil, refusal: .insufficientCapacity)
        XCTAssertThrowsError(try reply.requireMatching(request)) {
            XCTAssertEqual($0 as? ClusterEnrolledLinkError, .invalidHandshake)
        }
    }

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
                    }, sample: { report }, collectEvents: { _, _, _ in .cursorIntegrityMismatch }
                )
            }
            defer { server.cancel() }
            let session = try await ClusterEnrolledHeartbeat.establishControl(
                on: control, controlIdentity: fixture.control.localIdentity, membershipEpoch: epoch, timeout: timeout
            )
            defer { session.cancel() }
            let received = try await session.readCapacity(timeout: timeout)
            XCTAssertEqual(received, report)
            XCTAssertEqual(try received.sessionMode(), .observationOnly)
            let versioned = try await session.readCompatibleCapacity(timeout: timeout)
            XCTAssertEqual(versioned.capacity, report.capacity)
            XCTAssertEqual(versioned.pressure, report.pressure)
            XCTAssertEqual(versioned.productVersion, HostwrightIdentity.version)
            XCTAssertEqual(try versioned.sessionMode(), .operational)
            XCTAssertEqual(session.worker.certificateSHA256, fixture.worker.localIdentity.certificateSHA256)
            XCTAssertEqual(peer.peer.certificateSHA256, fixture.control.localIdentity.certificateSHA256)
            let header = withUnsafeBytes(of: session.clusterOperationUUID.uuid) { Data([7]) + Data($0) }
            let trace = try await withQUICTimeout(timeout) {
                let stream = try await session.openStream()
                defer { stream.cancel() }
                try await stream.sendFrame(header, maximumPayloadBytes: header.count)
                try await stream.finishSending()
                return try await stream.receiveFrame()
            }
            XCTAssertEqual(trace, try header + ControlPlaneCanonicalJSON.encode(versioned))
            var differentHeader = header
            differentHeader[differentHeader.index(before: differentHeader.endIndex)] ^= 1
            let mismatched = differentHeader
            try await withQUICTimeout(timeout) {
                let stream = try await session.openStream()
                defer { stream.cancel() }
                try await stream.sendFrame(mismatched, maximumPayloadBytes: mismatched.count)
                try await stream.finishSending()
                do {
                    let rejected = try await stream.receiveFrame()
                    XCTAssertNil(rejected)
                } catch is NWError {
                    // The worker may reset the rejected stream instead of sending EOF.
                }
            }
            // Network.framework may leave a placeholder stream unready past the open-marker deadline.
            try await Task.sleep(for: .seconds(11))
            let afterRejection = try await session.readCapacity(timeout: timeout)
            XCTAssertEqual(afterRejection, report)
            try await withQUICTimeout(timeout) {
                let stream = try await session.openStream(priority: .bulk)
                defer { stream.cancel() }
                let query = ClusterWorkerEventsQuery(targetNodeUUID: report.capacity.nodeID, after: nil)
                let reply = try await ClusterWorkerEventsWire.send(query, on: stream, operation: session.clusterOperationUUID)
                if case .page = reply {
                    XCTFail("The traced response must preserve the exact worker integrity result.")
                }
            }
        } catch {
            await listener.shutdown()
            throw error
        }
        await listener.shutdown()
    }

    func testPayloadMeasurementsExcludeFramingAndStreamNegotiation() async throws {
        let timeout = self.timeout
        let fixture = try HeartbeatFixture()
        let (listener, port) = try await ClusterQUICListener.listenLoopbackForTests(adapter: fixture.worker)
        defer { listener.cancel() }
        async let accepted = withQUICTimeout(timeout) {
            var arrivals = listener.links.makeAsyncIterator()
            let next = await arrivals.next()
            return try XCTUnwrap(next)
        }
        let control = try await ClusterQUICLink.connect(host: "127.0.0.1", port: port, adapter: fixture.control)
        defer { control.cancel() }
        let worker = try await accepted
        defer { worker.cancel() }
        XCTAssertNil(control.applicationMeasurement())
        control.beginApplicationMeasurements()
        worker.beginApplicationMeasurements()

        try await withQUICTimeout(timeout) {
            let outgoing = try await control.openStream(priority: .bulk)
            defer { outgoing.cancel() }
            var arrivals = worker.inboundStreams.makeAsyncIterator()
            let next = await arrivals.next()
            let incoming = try XCTUnwrap(next)
            defer { incoming.cancel() }
            XCTAssertEqual(control.applicationMeasurement()?.openStreams, 1)
            XCTAssertEqual(worker.applicationMeasurement()?.openStreams, 1)
            XCTAssertEqual(control.applicationMeasurement()?.payloadBytes, 0)

            let raw = Data([1, 2, 3])
            let framed = Data(repeating: 4, count: ClusterQUICStream.maximumChunkBytes + 1)
            try await outgoing.send(raw, priority: .bulk)
            let receivedRaw = try await incoming.receive(minimumBytes: raw.count, maximumBytes: raw.count)
            XCTAssertEqual(receivedRaw, raw)
            async let sent: Void = incoming.sendFrame(framed, maximumPayloadBytes: framed.count)
            let receivedFrame = try await outgoing.receiveFrame(maximumPayloadBytes: framed.count)
            XCTAssertEqual(receivedFrame, framed)
            try await sent

            try await outgoing.finishSending()
            let endOfRaw = try await incoming.receive()
            XCTAssertNil(endOfRaw)
            try await incoming.finishSending()
            let endOfFrames = try await outgoing.receiveFrame()
            XCTAssertNil(endOfFrames)
            for link in [control, worker] {
                XCTAssertEqual(link.applicationMeasurement()?.payloadBytes, UInt64(raw.count + framed.count))
                XCTAssertEqual(link.applicationMeasurement()?.openStreams, 0)
            }
        }
    }

    func testHeartbeatAndEventsRejectMismatchedTracesAndKeepLegacyPeersObservable() async throws {
        let timeout = self.timeout
        let fixture = try HeartbeatFixture()
        let (listener, port) = try await ClusterQUICListener.listenLoopbackForTests(adapter: fixture.worker)
        defer { listener.cancel() }
        async let accepted = withQUICTimeout(timeout) {
            var arrivals = listener.links.makeAsyncIterator()
            let next = await arrivals.next()
            return try XCTUnwrap(next)
        }
        let control = try await ClusterQUICLink.connect(host: "127.0.0.1", port: port, adapter: fixture.control)
        defer { control.cancel() }
        let worker = try await accepted
        defer { worker.cancel() }
        guard case .client(let peer) = worker.authenticatedPeer else {
            throw ClusterEnrolledLinkError.unauthorizedPeer
        }
        let report = fixture.report
        let legacyPending = AsyncStream<Void>.makeStream()
        let serving = Task {
            defer { legacyPending.continuation.finish() }
            try await withQUICTimeout(timeout) {
                let (session, _) = try await ClusterEnrolledLinkHandshake.acceptEnrolledSession(
                    on: worker, timeout: timeout, authorityForEpoch: { epoch in
                        try ClusterSessionAuthority(
                            clusterID: peer.peer.identity.clusterID, nodeID: peer.peer.identity.nodeID, membershipEpoch: epoch,
                            credentials: ClusterSessionCredentialCatalog([peer.sessionCredential]),
                            credentialGenerationAuthorizer: ExactControlCredential(peer: peer.peer)
                        )
                    }, authorizePurpose: { purpose in
                        guard purpose == .heartbeat else { throw ClusterEnrolledLinkError.unauthorizedPeer }
                    }
                )
                var incoming = worker.inboundStreams.makeAsyncIterator()
                let traceStream = await incoming.next()
                let traced = try XCTUnwrap(traceStream)
                defer { traced.cancel() }
                let trace = try await traced.receiveFrame(maximumPayloadBytes: ClusterEnrolledHeartbeat.capacityHeaderBytes)
                var wrongTrace = try XCTUnwrap(trace)
                XCTAssertEqual(wrongTrace.first, 7)
                let traceEnd = try await traced.receiveFrame(maximumPayloadBytes: 1)
                XCTAssertNil(traceEnd)
                let versioned = try ClusterNodeCapacityReport(capacity: report.capacity, pressure: report.pressure,
                                                              productVersion: HostwrightIdentity.version)
                wrongTrace[wrongTrace.index(before: wrongTrace.endIndex)] ^= 1
                try await traced.sendFrame(wrongTrace + ControlPlaneCanonicalJSON.encode(versioned))
                try await traced.finishSending()

                for response in [versioned, report] {
                    let replyMarker: UInt8 = response.productVersion == nil ? 2 : 6
                    let unsupportedMarkers: [UInt8] = replyMarker == 6 ? [7] : [7, 6]
                    for marker in unsupportedMarkers {
                        let next = await incoming.next()
                        let unsupported = try XCTUnwrap(next)
                        defer { unsupported.cancel() }
                        let probe = try await unsupported.receiveFrame(maximumPayloadBytes: ClusterEnrolledHeartbeat.capacityHeaderBytes)
                        XCTAssertEqual(probe?.first, marker)
                        let probeEnd = try await unsupported.receiveFrame(maximumPayloadBytes: 1)
                        XCTAssertNil(probeEnd)
                        try await unsupported.finishSending()
                    }
                    let next = await incoming.next()
                    let stream = try XCTUnwrap(next)
                    defer { stream.cancel() }
                    let request = try await stream.receiveFrame(maximumPayloadBytes: 1)
                    XCTAssertEqual(request, Data([replyMarker]))
                    let end = try await stream.receiveFrame(maximumPayloadBytes: 1)
                    XCTAssertNil(end)
                    _ = try await session.verifiedHandoff(nowMilliseconds: ClusterEnrolledLinkHandshake.milliseconds())
                    try await stream.sendFrame(ControlPlaneCanonicalJSON.encode(response))
                    try await stream.finishSending()
                }
                let operation = await session.authenticatedChallengeUUID
                let eventsHeader = try ClusterWorkerEventsWire.traceHeader(XCTUnwrap(operation))
                let wrongStream = await incoming.next()
                let wrongEvents = try XCTUnwrap(wrongStream)
                defer { wrongEvents.cancel() }
                let wrongEventsHeader = try await wrongEvents.receiveFrame()
                XCTAssertEqual(wrongEventsHeader, eventsHeader)
                _ = try await wrongEvents.receiveFrame()
                let wrongEventsEnd = try await wrongEvents.receiveFrame()
                XCTAssertNil(wrongEventsEnd)
                try await wrongEvents.sendFrame(ClusterWorkerEventsWire.traceHeader(UUID()))
                try await wrongEvents.finishSending()

                let probeStream = await incoming.next()
                let eventProbe = try XCTUnwrap(probeStream)
                let probeHeader = try await eventProbe.receiveFrame()
                XCTAssertEqual(probeHeader, eventsHeader)
                eventProbe.cancel()

                let legacyStream = await incoming.next()
                let legacyEvents = try XCTUnwrap(legacyStream)
                defer { legacyEvents.cancel() }
                let legacyMarker = try await legacyEvents.receiveFrame(maximumPayloadBytes: 1)
                XCTAssertEqual(legacyMarker, ClusterWorkerEventsWire.marker)
                try await ClusterWorkerEventsWire.serve(
                    on: legacyEvents, marker: ClusterWorkerEventsWire.marker, session: session
                ) { query, _, linkOperation in
                    XCTAssertEqual(query.targetNodeUUID, report.capacity.nodeID)
                    XCTAssertEqual(linkOperation, operation)
                    return .cursorIntegrityMismatch
                }

                let delayedProbeStream = await incoming.next()
                let delayedProbe = try XCTUnwrap(delayedProbeStream)
                let delayedProbeHeader = try await delayedProbe.receiveFrame()
                XCTAssertEqual(delayedProbeHeader, eventsHeader)
                delayedProbe.cancel()

                let delayedLegacyStream = await incoming.next()
                let delayedLegacy = try XCTUnwrap(delayedLegacyStream)
                defer { delayedLegacy.cancel() }
                let delayedLegacyMarker = try await delayedLegacy.receiveFrame(maximumPayloadBytes: 1)
                XCTAssertEqual(delayedLegacyMarker, ClusterWorkerEventsWire.marker)
                legacyPending.continuation.yield(())

                let concurrentStream = await incoming.next()
                let concurrentTrace = try XCTUnwrap(concurrentStream)
                defer { concurrentTrace.cancel() }
                let concurrentMarker = try await concurrentTrace.receiveFrame(maximumPayloadBytes: eventsHeader.count)
                XCTAssertEqual(concurrentMarker, eventsHeader)
                try await ClusterWorkerEventsWire.serve(on: concurrentTrace, marker: eventsHeader, session: session) { _, _, _ in
                    .cursorIntegrityMismatch
                }

                // Wait for the next traced request, which the control sends only after accepting the concurrent reply.
                let barrierStream = await incoming.next()
                let barrier = try XCTUnwrap(barrierStream)
                defer { barrier.cancel() }
                let barrierMarker = try await barrier.receiveFrame(maximumPayloadBytes: eventsHeader.count)
                XCTAssertEqual(barrierMarker, eventsHeader)
                try await ClusterWorkerEventsWire.serve(on: delayedLegacy, marker: ClusterWorkerEventsWire.marker, session: session) { _, _, _ in
                    .cursorIntegrityMismatch
                }
                try await ClusterWorkerEventsWire.serve(on: barrier, marker: eventsHeader, session: session) { _, _, _ in
                    .cursorIntegrityMismatch
                }

                for closeWithoutReply in [true, false] {
                    let next = await incoming.next()
                    let stream = try XCTUnwrap(next)
                    defer { stream.cancel() }
                    let marker = try await stream.receiveFrame(maximumPayloadBytes: eventsHeader.count)
                    XCTAssertEqual(marker, eventsHeader)
                    if closeWithoutReply {
                        _ = try await stream.receiveFrame()
                        let end = try await stream.receiveFrame(maximumPayloadBytes: 1)
                        XCTAssertNil(end)
                        try await stream.finishSending()
                    } else {
                        try await ClusterWorkerEventsWire.serve(on: stream, marker: eventsHeader, session: session) { _, _, linkOperation in
                            XCTAssertEqual(linkOperation, operation)
                            return .cursorIntegrityMismatch
                        }
                    }
                }
                try await session.close()
            }
        }
        defer { serving.cancel() }
        let session = try await ClusterEnrolledHeartbeat.establishControl(
            on: control, controlIdentity: fixture.control.localIdentity, membershipEpoch: ClusterMembershipEpoch(1), timeout: timeout
        )
        do {
            _ = try await session.readCompatibleCapacity(timeout: timeout)
            XCTFail("A report for a different trace must be refused without falling back.")
        } catch {
            XCTAssertEqual(error as? ClusterEnrolledLinkError, .unauthorizedPeer)
        }
        let legacyVersioned = try await session.readCompatibleCapacity(timeout: timeout)
        XCTAssertEqual(legacyVersioned.productVersion, HostwrightIdentity.version)
        XCTAssertEqual(try legacyVersioned.sessionMode(), .operational)
        let received = try await session.readCompatibleCapacity(timeout: timeout)
        XCTAssertEqual(received, report)
        XCTAssertEqual(try received.sessionMode(), .observationOnly)
        let query = ClusterWorkerEventsQuery(targetNodeUUID: report.capacity.nodeID, after: nil)
        do {
            _ = try await session.collectEvents(query, timeout: timeout)
            XCTFail("An event reply for a different link must be refused without falling back.")
        } catch let error as ClusterEnrolledLinkError {
            XCTAssertEqual(error, .unauthorizedPeer)
        }
        if case .page = try await session.collectEvents(query, timeout: timeout) {
            XCTFail("The legacy response must preserve the exact worker integrity result.")
        }
        async let delayed = session.collectEvents(query, timeout: timeout)
        var pending = legacyPending.stream.makeAsyncIterator()
        let legacyStarted: Void? = await pending.next()
        XCTAssertNotNil(legacyStarted)
        if case .page = try await session.collectEvents(query, timeout: timeout) {
            XCTFail("The traced response must preserve the exact worker integrity result.")
        }
        _ = try await session.collectEvents(query, timeout: timeout)
        do {
            _ = try await delayed
            XCTFail("An in-flight legacy reply must be refused after the session verifies tracing.")
        } catch ClusterWorkerEventsWire.TraceUnavailable.noReply {}
        do {
            _ = try await session.collectEvents(query, timeout: timeout)
            XCTFail("A session with verified event tracing must never fall back to a legacy frame.")
        } catch ClusterWorkerEventsWire.TraceUnavailable.noReply {}
        if case .page = try await session.collectEvents(query, timeout: timeout) {
            XCTFail("A transient missing reply must preserve event tracing on the same session.")
        }
        try await serving.value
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
