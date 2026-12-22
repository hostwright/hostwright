import Foundation
import Network
import Synchronization
import XCTest

@testable import HostwrightCluster
import HostwrightClusterTestSupport
import HostwrightControlPlane
import HostwrightCore
import HostwrightRuntime
import HostwrightScheduler
import HostwrightState

final class ClusterEnrolledHeartbeatInMemoryTests: XCTestCase {
    private let timeout: Duration = .seconds(5)

    func testRestoreSelectorAndReplyMatchTheRecoveryScope() throws {
        let scope = ClusterRestoreInventoryRequest(recoveryUUID: UUID(), clusterUUID: UUID(),
            controlNodeUUID: UUID(), workerNodeUUID: UUID())
        let request = ClusterRestoreInventoryWire.Request(nonce: UUID(), release: HostwrightIdentity.version, scope: scope)
        let bytes = try ControlPlaneCanonicalJSON.encode(request)
        let selector = ClusterOperationSelector.restoreInventory
        XCTAssertEqual(try ClusterRestoreInventoryWire.Request.decode(bytes, selector: selector.traced(for: scope.recoveryUUID))
            .scope, scope)
        XCTAssertThrowsError(try ClusterRestoreInventoryWire.Request.decode(bytes, selector: selector.traced(for: request.nonce)))
        let valid = try ClusterRestoreInventoryPage(request: scope, workerMembershipEpoch: 2, entries: [], nextProjectUUID: nil)
        XCTAssertNoThrow(try ClusterRestoreInventoryWire.Reply(nonce: request.nonce, release: request.release, page: valid)
            .requireMatching(request))
        let foreignScope = ClusterRestoreInventoryRequest(recoveryUUID: UUID(), clusterUUID: scope.clusterUUID,
            controlNodeUUID: scope.controlNodeUUID, workerNodeUUID: scope.workerNodeUUID)
        let foreign = try ClusterRestoreInventoryPage(request: foreignScope, workerMembershipEpoch: 2, entries: [], nextProjectUUID: nil)
        XCTAssertThrowsError(try ClusterRestoreInventoryWire.Reply(nonce: request.nonce, release: request.release, page: foreign)
            .requireMatching(request))
    }

    func testTracedTunnelPayloadPreservesByteReadsAndHalfClose() async throws {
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
        control.beginApplicationMeasurements()
        worker.beginApplicationMeasurements()

        try await withQUICTimeout(timeout) {
            let outgoing = try await control.openStream(priority: .bulk)
            defer { outgoing.cancel() }
            var arrivals = worker.inboundStreams.makeAsyncIterator()
            let incomingStream = await arrivals.next()
            let incoming = try XCTUnwrap(incomingStream)
            defer { incoming.cancel() }
            let operation = UUID()
            try await outgoing.traceServicePayload(operation: operation)
            try await incoming.traceServicePayload(operation: operation)
            try await outgoing.send(Data([1, 2]), priority: .bulk)
            try await outgoing.send(Data([3, 4, 5]), priority: .bulk)
            try await outgoing.finishSending()

            let combined = try await incoming.receive(minimumBytes: 3, maximumBytes: 3)
            let remaining = try await incoming.receive(minimumBytes: 3, maximumBytes: 3)
            let end = try await incoming.receive()
            XCTAssertEqual(combined, Data([1, 2, 3]))
            XCTAssertEqual(remaining, Data([4, 5]))
            XCTAssertNil(end)

            let response = Data(repeating: 6, count: ClusterQUICStream.maximumChunkBytes)
            try await incoming.send(response, priority: .bulk)
            try await incoming.finishSending()
            let received = try await outgoing.receive(minimumBytes: response.count)
            let final = try await outgoing.receive()
            XCTAssertEqual(received, response)
            XCTAssertNil(final)
            XCTAssertEqual(control.applicationMeasurement()?.payloadBytes, UInt64(response.count + 5))
            XCTAssertEqual(worker.applicationMeasurement()?.payloadBytes, UInt64(response.count + 5))

            let mismatched = try await control.openStream(priority: .bulk)
            defer { mismatched.cancel() }
            let mismatchedPeer = await arrivals.next()
            let raw = try XCTUnwrap(mismatchedPeer)
            defer { raw.cancel() }
            try await mismatched.traceServicePayload(operation: operation)
            let foreign = withUnsafeBytes(of: UUID().uuid) { Data($0) } + Data([1])
            try await raw.sendFrame(foreign)
            do {
                _ = try await mismatched.receive()
                XCTFail("A foreign operation UUID reached the tunnel payload.")
            } catch {
                XCTAssertEqual(error as? ClusterEnrolledLinkError, .unauthorizedPeer)
            }
            XCTAssertEqual(control.applicationMeasurement()?.payloadBytes, UInt64(response.count + 5))
        }
    }

    func testRelaySelectorUsesTheSourceOperation() throws {
        let sourceOperation = UUID()
        let destinationOperation = UUID()
        let request = ClusterServiceRelayWire.Request(requestUUID: UUID(), projectUUID: UUID(),
            operationUUID: sourceOperation, sourceAssignmentUUID: UUID(), destinationNodeUUID: UUID(),
            placementID: UUID(), service: "web", port: 8080, release: HostwrightIdentity.version)
        let body = try ControlPlaneCanonicalJSON.encode(request)
        let selector = ClusterOperationSelector.serviceRelay
        XCTAssertEqual(try ClusterServiceRelayWire.Request.decode(body, selector: selector.traced(for: sourceOperation))
            .operationUUID, sourceOperation)
        XCTAssertNoThrow(try ClusterServiceRelayWire.Request.decode(body, selector: selector.legacy))
        for invalid in [selector.traced(for: destinationOperation),
                        ClusterOperationSelector.workerService.traced(for: sourceOperation)] {
            XCTAssertThrowsError(try ClusterServiceRelayWire.Request.decode(body, selector: invalid)) {
                XCTAssertEqual($0 as? ClusterEnrolledLinkError, .unauthorizedPeer)
            }
        }
    }

    func testServiceStreamSelectorMatchesTheAssignmentOperation() throws {
        let node = UUID()
        let operation = UUID()
        let digest = String(repeating: "a", count: 64)
        let binding = try ClusterAssignmentBinding(assignmentUUID: UUID(), projectUUID: UUID(), generation: 1,
            fencingToken: UUID(), manifestSHA256: digest, placementMapSHA256: digest, nodePlanSHA256: digest)
        let target = try ClusterDependencyTarget(projectUUID: binding.projectUUID, nodeUUID: node, placementID: UUID(),
            placementEpoch: 1, assignmentGeneration: binding.generation)
        let collection = ClusterWorkerReadinessCollection(targetNodeUUID: node, operationUUID: operation,
            binding: binding, targets: [target])
        let open = try ClusterWorkerServiceStreamRequest(sourceNodeUUID: UUID(), target: collection, serviceName: "web", port: 8080)
        let body = try ControlPlaneCanonicalJSON.encode(open)
        let selector = ClusterOperationSelector.workerService
        XCTAssertEqual(try ClusterWorkerServiceStreamWire.decodeRequest(body, selector: selector.traced(for: operation))
            .target.operationUUID, operation)
        XCTAssertNoThrow(try ClusterWorkerServiceStreamWire.decodeRequest(body, selector: selector.legacy))
        for invalid in [selector.traced(for: collection.requestUUID),
                        ClusterOperationSelector.imagePreparation.traced(for: operation)] {
            XCTAssertThrowsError(try ClusterWorkerServiceStreamWire.decodeRequest(body, selector: invalid)) {
                XCTAssertEqual($0 as? ClusterEnrolledLinkError, .unauthorizedPeer)
            }
        }
    }

    func testRelayReceiverRejectsUntracedOpeningOnTracedLink() async throws {
        let timeout = self.timeout
        let fixture = try HeartbeatFixture()
        let (listener, port) = try await ClusterQUICListener.listenLoopbackForTests(adapter: fixture.worker)
        defer { listener.cancel() }
        async let accepted = withQUICTimeout(timeout) {
            var arrivals = listener.links.makeAsyncIterator()
            let link = await arrivals.next()
            return try XCTUnwrap(link)
        }
        let control = try await ClusterQUICLink.connect(host: "127.0.0.1", port: port, adapter: fixture.control)
        defer { control.cancel() }
        let worker = try await accepted
        defer { worker.cancel() }
        XCTAssertTrue(control.tracesHandshake)
        let outgoing = try await worker.openStream(priority: .bulk)
        defer { outgoing.cancel() }
        try await outgoing.sendFrame(ClusterServiceRelayWire.selector.legacy)
        try await withQUICTimeout(timeout) {
            var streams = control.inboundStreams.makeAsyncIterator()
            let stream = await streams.next()
            let incoming = try XCTUnwrap(stream)
            defer { incoming.cancel() }
            do {
                _ = try await ClusterServiceRelayWire.receiveRequest(on: incoming, requiresTrace: control.tracesHandshake) {
                    XCTFail("A legacy opening must fail before relay authorization.")
                }
                XCTFail("A traced link must reject a legacy relay opening.")
            } catch let error as ClusterEnrolledLinkError {
                XCTAssertEqual(error, .invalidHandshake)
            }
        }
    }

    func testImagePreparationSelectorBindsTheOperationBeforeExecution() throws {
        let digest = "sha256:" + String(repeating: "a", count: 64)
        let request = try ClusterWorkerImagePullRequest(nodeUUID: UUID(),
            reference: "registry.invalid/fixture@\(digest)", platform: "linux/arm64", provider: .automatic)
        let body = try ControlPlaneCanonicalJSON.encode(request)
        let selector = ClusterOperationSelector.imagePreparation.traced(for: request.requestUUID)
        XCTAssertEqual(selector.count, 17)
        XCTAssertNoThrow(try ClusterOperationSelector.imagePreparation.validate(selector))
        XCTAssertEqual(try ClusterWorkerImagePullWire.decodeRequest(body, selector: selector), request)
        XCTAssertEqual(try ClusterWorkerImagePullWire.decodeRequest(body, selector: ClusterOperationSelector.imagePreparation.legacy), request)
        XCTAssertThrowsError(try ClusterOperationSelector.imagePreparation.validate(Data(selector.dropLast())))
        let other = ClusterOperationSelector.imagePreparation.traced(for: UUID())
        XCTAssertThrowsError(try ClusterWorkerImagePullWire.decodeRequest(body, selector: other)) {
            XCTAssertEqual($0 as? ClusterEnrolledLinkError, .unauthorizedPeer)
        }
    }

    func testImagePreparationCanSendTheLegacyRequestAfterASelectorRefusal() async throws {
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
        let digest = "sha256:" + String(repeating: "b", count: 64)
        let reference = "registry.invalid/image@\(digest)"
        let request = try ClusterWorkerImagePullRequest(nodeUUID: fixture.report.capacity.nodeID,
            reference: reference, platform: "linux/arm64", provider: .automatic)
        let lock = try RuntimeImageDigestLock(requestedReference: reference, resolvedReference: reference,
            descriptorDigest: digest, variantDigest: digest, operatingSystem: "linux", architecture: "arm64",
            providerID: .appleContainerCLI, capabilitySHA256: String(repeating: "c", count: 64), nodeUUID: request.nodeUUID)
        struct LegacyReply: Encodable {
            let requestUUID: UUID
            let lock: RuntimeImageDigestLock
        }

        let legacyWorker = Task {
            try await withQUICTimeout(timeout) {
                var streams = worker.inboundStreams.makeAsyncIterator()
                let probe = await streams.next()
                let first = try XCTUnwrap(probe)
                let selector = try await first.receiveFrame(maximumPayloadBytes: 17)
                XCTAssertEqual(selector, ClusterOperationSelector.imagePreparation.traced(for: request.requestUUID))
                try await first.finishSending()
                first.cancel()

                let fallback = await streams.next()
                let second = try XCTUnwrap(fallback)
                defer { second.cancel() }
                let oldMarker = try await second.receiveFrame(maximumPayloadBytes: 1)
                XCTAssertEqual(oldMarker, Data([52]))
                let body = try await second.receiveFrame(maximumPayloadBytes: 8_192)
                XCTAssertEqual(try JSONDecoder().decode(ClusterWorkerImagePullRequest.self, from: XCTUnwrap(body)), request)
                let end = try await second.receiveFrame(maximumPayloadBytes: 1)
                XCTAssertNil(end)
                let legacy = LegacyReply(requestUUID: request.requestUUID, lock: lock)
                try await second.sendFrame(ControlPlaneCanonicalJSON.encode(legacy), maximumPayloadBytes: 8_192)
                try await second.finishSending()
            }
        }
        defer { legacyWorker.cancel() }
        let result = try await withQUICTimeout(timeout) {
            let opened = try await ClusterOperationSelector.imagePreparation.open(operation: request.requestUUID,
                openStream: { try await control.openStream(priority: .bulk) },
                previouslyTraced: { false }, recordTrace: { XCTFail("The legacy worker did not acknowledge tracing.") },
                authorize: {})
            defer { opened.stream.cancel() }
            return try await ClusterWorkerImagePullWire.send(request, on: opened.stream, authorize: opened.authorize)
        }
        try await legacyWorker.value
        XCTAssertEqual(result, lock)
    }

    func testTraceNegotiationPreventsAnUnansweredSelectorFromFallingBack() async throws {
        let fixture = try HeartbeatFixture()
        let timeout = self.timeout
        let (listener, port) = try await ClusterQUICListener.listenLoopbackForTests(adapter: fixture.worker)
        defer { listener.cancel() }
        async let accepted = withQUICTimeout(timeout) {
            var links = listener.links.makeAsyncIterator()
            let link = await links.next()
            return try XCTUnwrap(link)
        }
        let control = try await ClusterQUICLink.connect(host: "127.0.0.1", port: port, adapter: fixture.control)
        defer { control.cancel() }
        let worker = try await accepted
        defer { worker.cancel() }
        XCTAssertTrue(control.tracesHandshake)
        let selector = ClusterOperationSelector.imagePreparation
        let operation = UUID()
        async let refused: Void = withQUICTimeout(timeout) {
            var incoming = worker.inboundStreams.makeAsyncIterator()
            let next = await incoming.next()
            let stream = try XCTUnwrap(next)
            defer { stream.cancel() }
            let header = try await stream.receiveFrame(maximumPayloadBytes: ClusterOperationSelector.maximumBytes)
            XCTAssertEqual(header, selector.traced(for: operation))
            try await stream.finishSending()
        }
        do {
            let unexpected = try await withQUICTimeout(timeout) {
                try await control.openOperationStream(selector, operation: operation, authorize: {})
            }
            unexpected.stream.cancel()
            XCTFail("A traced link must refuse an unanswered selector.")
        } catch {
            XCTAssertEqual(error as? ClusterEnrolledLinkError, .unauthorizedPeer)
        }
        try await refused
    }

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

    func testRunPreviewAndExecutionUseTheListenerHarnessDecoders() throws {
        let request = try runRequest(HeartbeatFixture())
        let preview = try ClusterWorkerRunPreviewRequest(clusterUUID: request.clusterUUID, nodeUUID: request.intent.nodeUUID,
            operationUUID: request.intent.operationUUID, baseOperationUUID: request.intent.baseOperationUUID,
            assignment: request.intent.assignment, service: request.intent.serviceName, timeoutSeconds: Int(request.intent.timeoutSeconds))
        let planned = ClusterWorkerRunPreviewWire.Reply(requestUUID: preview.requestUUID, operationUUID: preview.operationUUID,
            planJSON: request.planJSON)
        let completed = ClusterWorkerRunWire.Reply(requestUUID: request.requestUUID, operationUUID: request.intent.operationUUID,
            nodePlanSHA256: request.intent.nodePlanSHA256, receipt: nil)

        let previewBytes = try ControlPlaneCanonicalJSON.encode(preview)
        let requestBytes = try ControlPlaneCanonicalJSON.encode(request)
        let planBytes = try ControlPlaneCanonicalJSON.encode(planned)
        let receiptBytes = try ControlPlaneCanonicalJSON.encode(completed)
        for bytes in [previewBytes, requestBytes, planBytes, receiptBytes] {
            ClusterListenerDecoderHarness.evaluateWire(bytes)
        }
        let decodedPreview = try ClusterWorkerRunPreviewWire.decodeRequest(previewBytes)
        let decodedRequest = try ClusterWorkerRunWire.decodeRequest(requestBytes)
        XCTAssertEqual(decodedPreview.assignment, preview.assignment)
        XCTAssertEqual(decodedRequest.intent, request.intent)
        try ClusterWorkerRunPreviewWire.decodeReply(planBytes).validate(for: decodedPreview)
        try ClusterWorkerRunWire.decodeReply(receiptBytes).validate(for: decodedRequest)
    }

    func testRunReplyRejectsAnExitFromAnotherOperation() throws {
        let fixture = try HeartbeatFixture()
        let request = try runRequest(fixture)
        let unrelated = ClusterWorkerRunJournal.Receipt(exit: .init(runtimeInstanceID: UUID().uuidString.lowercased(),
            initExit: .init(operationID: UUID().uuidString.lowercased(), exitCode: 0)),
            absenceSHA256: String(repeating: "e", count: 64), finishedAtMilliseconds: 1)
        let reply = ClusterWorkerRunWire.Reply(requestUUID: request.requestUUID, operationUUID: request.intent.operationUUID,
            nodePlanSHA256: request.intent.nodePlanSHA256, receipt: unrelated)
        XCTAssertThrowsError(try reply.validate(for: request)) {
            XCTAssertEqual($0 as? ClusterEnrolledLinkError, .invalidHandshake)
        }
    }

    func testWorkerRunRetriesOverAReconnectedAuthenticatedLink() async throws {
        let fixture = try HeartbeatFixture()
        let request = try runRequest(fixture)
        let exit = RuntimeExitedInstance(runtimeInstanceID: UUID().uuidString.lowercased(),
            initExit: .init(operationID: request.intent.operationUUID.uuidString.lowercased(), exitCode: 7))
        let receipt = ClusterWorkerRunJournal.Receipt(exit: exit, absenceSHA256: String(repeating: "e", count: 64), finishedAtMilliseconds: 1)
        let attempts = RunLinkAttempts()
        let (listener, port) = try await ClusterQUICListener.listenLoopbackForTests(adapter: fixture.worker)
        do {
            do {
                _ = try await exchangeRun(request, fixture: fixture, listener: listener, port: port, attempts: attempts, receipt: receipt)
                XCTFail("The retired link returned a receipt.")
            } catch {}
            let retry = try ClusterWorkerRunRequest(clusterUUID: request.clusterUUID, intent: request.intent, planJSON: request.planJSON)
            XCTAssertNotEqual(retry.requestUUID, request.requestUUID)
            let recovered = try await exchangeRun(retry, fixture: fixture, listener: listener, port: port, attempts: attempts, receipt: receipt)
            XCTAssertEqual(recovered, receipt)
            let received = await attempts.requests
            XCTAssertEqual(received, [request.requestUUID, retry.requestUUID])
        } catch {
            await listener.shutdown()
            throw error
        }
        await listener.shutdown()
    }

    private func exchangeRun(
        _ request: ClusterWorkerRunRequest, fixture: HeartbeatFixture, listener: ClusterQUICListener, port: UInt16,
        attempts: RunLinkAttempts, receipt: ClusterWorkerRunJournal.Receipt
    ) async throws -> ClusterWorkerRunJournal.Receipt? {
        let timeout = self.timeout
        async let accepted = withQUICTimeout(timeout) {
            var arrivals = listener.links.makeAsyncIterator()
            let next = await arrivals.next()
            return try XCTUnwrap(next)
        }
        let control = try await ClusterQUICLink.connect(host: "127.0.0.1", port: port, adapter: fixture.control)
        defer { control.cancel() }
        let worker = try await accepted
        guard case .client(let peer) = worker.authenticatedPeer else { throw ClusterEnrolledLinkError.unauthorizedPeer }
        let epoch = ClusterMembershipEpoch(2)
        let report = fixture.report
        let server = Task {
            try await ClusterEnrolledHeartbeat.serve(on: worker, timeout: timeout, authorityForEpoch: { proposed in
                guard proposed == epoch else { throw ClusterEnrolledLinkError.unauthorizedPeer }
                return try ClusterSessionAuthority(clusterID: peer.peer.identity.clusterID, nodeID: peer.peer.identity.nodeID,
                    membershipEpoch: proposed, credentials: ClusterSessionCredentialCatalog([peer.sessionCredential]),
                    credentialGenerationAuthorizer: ExactControlCredential(peer: peer.peer))
            }, sample: { report }, executeRun: { received, _, requireLive in
                try requireLive()
                guard received.intent == request.intent, received.planJSON == request.planJSON else {
                    throw ClusterEnrolledLinkError.invalidHandshake
                }
                if await attempts.isFirst(received.requestUUID) { worker.cancel() }
                return receipt
            }, previewRun: { received, _, requireLive in
                try requireLive()
                guard received.operationUUID == request.intent.operationUUID,
                      received.assignment == request.intent.assignment,
                      received.service == request.intent.serviceName else { throw ClusterEnrolledLinkError.invalidHandshake }
                return request.planJSON
            })
        }
        defer { worker.cancel(); server.cancel() }
        let session = try await ClusterEnrolledHeartbeat.establishControl(
            on: control, controlIdentity: fixture.control.localIdentity, membershipEpoch: epoch, timeout: timeout)
        defer { session.cancel() }
        let preview = try ClusterWorkerRunPreviewRequest(clusterUUID: request.clusterUUID, nodeUUID: request.intent.nodeUUID,
            operationUUID: request.intent.operationUUID, baseOperationUUID: request.intent.baseOperationUUID,
            assignment: request.intent.assignment, service: request.intent.serviceName, timeoutSeconds: Int(request.intent.timeoutSeconds))
        let plan = try await session.previewRun(preview, timeout: timeout, authorize: {})
        XCTAssertEqual(plan, request.planJSON)
        try await withQUICTimeout(timeout) {
            let mismatched = try await session.openStream()
            defer { mismatched.cancel() }
            let header = ClusterOperationSelector.runExecution.traced(for: request.requestUUID)
            try await mismatched.sendFrame(header)
            let acknowledgement = try await mismatched.receiveFrame()
            XCTAssertEqual(acknowledgement, header)
            try await mismatched.sendFrame(ControlPlaneCanonicalJSON.encode(request))
            try await mismatched.finishSending()
            do {
                let reply = try await mismatched.receiveFrame()
                XCTAssertNil(reply)
            } catch is NWError {
                // Network.framework may reset a rejected stream instead of returning EOF.
            }
        }
        return try await session.executeRun(request, timeout: timeout, authorize: {})
    }

    private func runRequest(_ fixture: HeartbeatFixture) throws -> ClusterWorkerRunRequest {
        let project = UUID()
        let operation = UUID()
        let digest = String(repeating: "a", count: 64)
        let binding = try ClusterAssignmentBinding(assignmentUUID: UUID(), projectUUID: project, generation: 1, fencingToken: UUID(),
            manifestSHA256: digest, placementMapSHA256: digest, nodePlanSHA256: digest)
        let ownership = RuntimeInventoryOwnershipEvidence(resourceUUID: ClusterWorkerRunIntent.resourceUUID(operationUUID: operation),
            projectUUID: project.uuidString.lowercased(), resourceGeneration: 1, projectGeneration: 1,
            providerID: .appleContainerization, providerGeneration: 1, fencingToken: ClusterWorkerRunIntent.fencingToken(operationUUID: operation))
        let intent = try ClusterWorkerRunIntent(operationUUID: operation, baseOperationUUID: UUID(), assignment: binding,
            nodeUUID: fixture.report.capacity.nodeID, projectName: "demo", serviceName: "api", ownership: ownership, nodePlanSHA256: digest,
            capabilitySHA256: digest, imageDescriptorDigest: "sha256:" + digest, confirmationSHA256: String(repeating: "b", count: 64),
            subjectID: "test-operator", timeoutSeconds: 10,
            dispatchDeadlineMilliseconds: Int64(Date().addingTimeInterval(30).timeIntervalSince1970 * 1_000))
        let cluster = try XCTUnwrap(UUID(uuidString: fixture.control.clusterID.rawValue))
        return try ClusterWorkerRunRequest(clusterUUID: cluster, intent: intent, planJSON: "{}")
    }

    func testEnrolledHandshakeTracesOnBothPeersAndSupportsEitherLegacyDirection() async throws {
        let fixture = try HeartbeatFixture()
        let timeout = self.timeout
        let epoch = ClusterMembershipEpoch(2)
        for (controlTrace, workerTrace) in [(true, true), (true, false), (false, true)] {
            let (listener, port) = try await ClusterQUICListener.listenLoopbackForTests(
                adapter: fixture.worker, traceHandshake: workerTrace
            )
            defer { listener.cancel() }
            async let accepted = withQUICTimeout(timeout) {
                var links = listener.links.makeAsyncIterator()
                let link = await links.next()
                return try XCTUnwrap(link)
            }
            let control = try await ClusterQUICLink.connect(host: "127.0.0.1", port: port, adapter: fixture.control,
                                                            handshakeTimeout: timeout, traceHandshake: controlTrace)
            defer { control.cancel() }
            let worker = try await accepted
            defer { worker.cancel() }
            XCTAssertEqual(control.tracesHandshake, controlTrace && workerTrace)
            XCTAssertEqual(worker.tracesHandshake, controlTrace && workerTrace)
            async let admitted = ClusterEnrolledLinkHandshake.acceptEnrolledSession(
                on: worker, timeout: timeout, authorityForEpoch: { proposed in
                    XCTAssertEqual(proposed, epoch)
                    return try Self.handshakeAuthority(worker, epoch: proposed)
                }, authorizePurpose: { XCTAssertEqual($0, .heartbeat) }
            )
            let operation = try await ClusterEnrolledLinkHandshake.authenticateEnrolledSession(
                on: control, identity: fixture.control.localIdentity, membershipEpoch: epoch,
                purpose: .heartbeat, timeout: timeout
            )
            let (session, purpose) = try await admitted
            let admittedOperation = await session.authenticatedOperationUUID
            XCTAssertEqual(purpose, .heartbeat)
            XCTAssertEqual(admittedOperation, operation)
            try await session.close()
        }
    }

    func testTracedHandshakeRejectsAProofWithADifferentOperation() async throws {
        let fixture = try HeartbeatFixture()
        let timeout = self.timeout
        let epoch = ClusterMembershipEpoch(2)
        let (listener, port) = try await ClusterQUICListener.listenLoopbackForTests(adapter: fixture.worker)
        defer { listener.cancel() }
        async let accepted = withQUICTimeout(timeout) {
            var links = listener.links.makeAsyncIterator()
            let link = await links.next()
            return try XCTUnwrap(link)
        }
        let control = try await ClusterQUICLink.connect(host: "127.0.0.1", port: port, adapter: fixture.control)
        defer { control.cancel() }
        let worker = try await accepted
        defer { worker.cancel() }
        let authority = try Self.handshakeAuthority(worker, epoch: epoch)
        let admission = Task {
            try await ClusterEnrolledLinkHandshake.acceptWorker(on: worker, authority: authority, timeout: timeout)
        }
        defer { admission.cancel() }
        XCTAssertTrue(control.tracesHandshake)
        let stream = try await control.openStream()
        defer { stream.cancel() }
        let operation = UUID()
        try await ClusterHandshakeFrame.send(Data([1]), operation: operation, to: stream, limit: 1)
        let framedChallenge = try await ClusterHandshakeFrame.receive(from: stream, operation: operation,
            limit: ClusterEnrolledLinkHandshake.challengeLimit)
        let challenge = try ClusterSessionWireContract.decodeChallenge(XCTUnwrap(framedChallenge), operation: operation)
        XCTAssertEqual(challenge.operationUUID, operation)
        XCTAssertNotEqual(UUID(uuidString: challenge.challengeID), operation)
        try await ClusterHandshakeFrame.send(Data([1]), operation: UUID(), to: stream, limit: 1)
        do {
            _ = try await admission.value
            XCTFail("A foreign trace must not authorize a session.")
        } catch {
            XCTAssertEqual(error as? ClusterEnrolledLinkError, .invalidHandshake)
        }
    }

    private static func handshakeAuthority(
        _ worker: ClusterQUICLink, epoch: ClusterMembershipEpoch
    ) throws -> ClusterSessionAuthority {
        guard case .client(let peer) = worker.authenticatedPeer else { throw ClusterEnrolledLinkError.unauthorizedPeer }
        return try ClusterSessionAuthority(clusterID: peer.peer.identity.clusterID, nodeID: peer.peer.identity.nodeID,
            membershipEpoch: epoch, credentials: ClusterSessionCredentialCatalog([peer.sessionCredential]),
            credentialGenerationAuthorizer: ExactControlCredential(peer: peer.peer))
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
            let eventRequests = Mutex<[UUID]>([])
            let server = Task {
                try await ClusterEnrolledHeartbeat.serve(
                    on: worker, timeout: timeout, authorityForEpoch: { proposed in
                        guard proposed == epoch else { throw ClusterEnrolledLinkError.unauthorizedPeer }
                        return try ClusterSessionAuthority(
                            clusterID: peer.peer.identity.clusterID, nodeID: peer.peer.identity.nodeID,
                            membershipEpoch: proposed, credentials: ClusterSessionCredentialCatalog([peer.sessionCredential]),
                            credentialGenerationAuthorizer: ExactControlCredential(peer: peer.peer)
                        )
                    }, sample: { report }, collectEvents: { query, _, operation in
                        XCTAssertEqual(query.targetNodeUUID, report.capacity.nodeID)
                        eventRequests.withLock { $0.append(operation) }
                        return .cursorIntegrityMismatch
                    }
                )
            }
            defer { server.cancel() }
            let session = try await ClusterEnrolledHeartbeat.establishControl(
                on: control, controlIdentity: fixture.control.localIdentity, membershipEpoch: epoch, timeout: timeout
            )
            defer { session.cancel() }
            let received = try await session.readCapacity(timeout: timeout)
            XCTAssertEqual(received.capacity, report.capacity)
            XCTAssertEqual(try received.sessionMode(), .operational)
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
            XCTAssertEqual(afterRejection, versioned)
            let operation = session.clusterOperationUUID
            let marker = ClusterWorkerEventsWire.Format.frameTrace.marker(operation: operation)
            let query = ClusterWorkerEventsQuery(targetNodeUUID: report.capacity.nodeID, after: nil)
            let body = try ControlPlaneCanonicalJSON.encode(query)
            var foreignMarker = marker
            foreignMarker[foreignMarker.index(before: foreignMarker.endIndex)] ^= 1
            for invalid in [body, Data(marker.dropLast()), foreignMarker + body, marker + Data([32]) + body] {
                try await withQUICTimeout(timeout) {
                    let stream = try await session.openStream(priority: .bulk)
                    defer { stream.cancel() }
                    try await stream.sendFrame(marker)
                    try await stream.sendFrame(invalid)
                    try await stream.finishSending()
                    do {
                        let reply = try await stream.receiveFrame()
                        XCTAssertNil(reply)
                    } catch is NWError {
                        // A rejected stream can end with either a reset or EOF.
                    }
                }
            }
            XCTAssertEqual(eventRequests.withLock { $0 }, [])
            enum Authorization: Error { case changed }
            let authorizationChecks = Mutex(0)
            do {
                _ = try await session.collectEvents(query, timeout: timeout) {
                    let count = authorizationChecks.withLock { count in
                        count += 1
                        return count
                    }
                    if count > 2 { throw Authorization.changed }
                }
                XCTFail("The event request must stop when authorization changes before the body is sent.")
            } catch Authorization.changed {}
            XCTAssertEqual(authorizationChecks.withLock { $0 }, 3)
            XCTAssertEqual(eventRequests.withLock { $0 }, [])
            if case .page = try await session.collectEvents(query, timeout: timeout) {
                XCTFail("The traced response must preserve the exact worker integrity result.")
            }
            XCTAssertEqual(eventRequests.withLock { $0 }, [operation])
            let legacyOpenings = [Data([2]), Data([6]), ClusterOperationSelector.imagePreparation.legacy,
                                  ClusterWorkerEventsWire.Format.legacy.marker(operation: operation),
                                  ClusterWorkerEventsWire.Format.streamTrace.marker(operation: operation)]
            for opening in legacyOpenings {
                try await withQUICTimeout(timeout) {
                    let stream = try await session.openStream(priority: .bulk)
                    defer { stream.cancel() }
                    try await stream.sendFrame(opening)
                    do {
                        let reply = try await stream.receiveFrame()
                        XCTAssertNil(reply, "A traced link must reject an operation with an untraced frame.")
                    } catch is NWError {
                        // The worker may reset a refused stream.
                    }
                }
            }
            XCTAssertEqual(eventRequests.withLock { $0 }, [operation])
        } catch {
            await listener.shutdown()
            throw error
        }
        await listener.shutdown()
    }

    func testLegacyControlCanUseAnUntracedHeartbeatOnANegotiatedV1Link() async throws {
        let fixture = try HeartbeatFixture()
        let timeout = self.timeout
        let epoch = ClusterMembershipEpoch(2)
        let (listener, port) = try await ClusterQUICListener.listenLoopbackForTests(adapter: fixture.worker)
        defer { listener.cancel() }
        async let accepted = withQUICTimeout(timeout) {
            var links = listener.links.makeAsyncIterator()
            let link = await links.next()
            return try XCTUnwrap(link)
        }
        let control = try await ClusterQUICLink.connect(host: "127.0.0.1", port: port, adapter: fixture.control,
                                                       handshakeTimeout: timeout, traceHandshake: false)
        defer { control.cancel() }
        let worker = try await accepted
        defer { worker.cancel() }
        async let serve: Void = ClusterEnrolledHeartbeat.serve(on: worker, timeout: timeout, authorityForEpoch: { proposed in
            XCTAssertEqual(proposed, epoch)
            return try Self.handshakeAuthority(worker, epoch: proposed)
        }, sample: { fixture.report })
        let session = try await ClusterEnrolledHeartbeat.establishControl(
            on: control, controlIdentity: fixture.control.localIdentity, membershipEpoch: epoch, timeout: timeout
        )
        XCTAssertFalse(session.requiresTracedOperations)
        let report = try await session.readCapacity(timeout: timeout)
        XCTAssertEqual(report, fixture.report)
        session.cancel()
        try await serve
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
        let (listener, port) = try await ClusterQUICListener.listenLoopbackForTests(adapter: fixture.worker, traceHandshake: false)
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
        let streamTracePending = AsyncStream<Void>.makeStream()
        let currentReplyAccepted = AsyncStream<Void>.makeStream()
        let serving = Task {
            defer { streamTracePending.continuation.finish() }
            try await withQUICTimeout(.seconds(15)) {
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
                let challenge = await session.authenticatedOperationUUID
                let operation = try XCTUnwrap(challenge)
                let frameMarker = ClusterWorkerEventsWire.Format.frameTrace.marker(operation: operation)
                let streamMarker = ClusterWorkerEventsWire.Format.streamTrace.marker(operation: operation)
                let legacyMarker = ClusterWorkerEventsWire.Format.legacy.marker(operation: operation)
                let reply: ClusterWorkerEventsWire.Handler = { query, _, linkOperation in
                    XCTAssertEqual(query.targetNodeUUID, report.capacity.nodeID)
                    XCTAssertEqual(linkOperation, operation)
                    return .cursorIntegrityMismatch
                }
                func eventStream(_ expected: Data) async throws -> ClusterQUICStream {
                    let next = await incoming.next()
                    let stream = try XCTUnwrap(next)
                    let marker = try await stream.receiveFrame(maximumPayloadBytes: ClusterEnrolledHeartbeat.capacityHeaderBytes)
                    XCTAssertEqual(marker, expected)
                    return stream
                }
                func omitReply(_ expected: Data) async throws {
                    let stream = try await eventStream(expected)
                    defer { stream.cancel() }
                    _ = try await stream.receiveFrame()
                    let end = try await stream.receiveFrame(maximumPayloadBytes: 1)
                    XCTAssertNil(end)
                    try await stream.finishSending()
                }
                func serveEvent(_ marker: Data) async throws {
                    let stream = try await eventStream(marker)
                    defer { stream.cancel() }
                    try await ClusterWorkerEventsWire.serve(on: stream, marker: marker, session: session, handler: reply)
                }
                func serveOlderRelease() async throws {
                    struct LegacyReply: Encodable {
                        let request: ClusterWorkerEventsQuery
                        let workerRelease = "0.0.2"
                        let reply = ClusterWorkerEventsReply.cursorIntegrityMismatch
                    }
                    let stream = try await eventStream(legacyMarker)
                    defer { stream.cancel() }
                    let bytes = try await stream.receiveFrame()
                    let query = try JSONDecoder().decode(ClusterWorkerEventsQuery.self, from: XCTUnwrap(bytes))
                    let end = try await stream.receiveFrame(maximumPayloadBytes: 1)
                    XCTAssertNil(end)
                    try await stream.sendFrame(ControlPlaneCanonicalJSON.encode(LegacyReply(request: query)))
                    try await stream.finishSending()
                }

                let wrongEvents = try await eventStream(frameMarker)
                defer { wrongEvents.cancel() }
                let tracedRequest = try await wrongEvents.receiveFrame()
                XCTAssertTrue(try XCTUnwrap(tracedRequest).starts(with: frameMarker))
                let wrongEventsEnd = try await wrongEvents.receiveFrame(maximumPayloadBytes: 1)
                XCTAssertNil(wrongEventsEnd)
                var foreignReply = frameMarker
                foreignReply[foreignReply.index(before: foreignReply.endIndex)] ^= 1
                try await wrongEvents.sendFrame(foreignReply)
                try await wrongEvents.finishSending()

                try await omitReply(frameMarker)
                try await omitReply(streamMarker)
                try await serveOlderRelease()
                try await omitReply(frameMarker)
                try await serveEvent(streamMarker)

                try await omitReply(frameMarker)
                let delayedStreamTrace = try await eventStream(streamMarker)
                defer { delayedStreamTrace.cancel() }
                streamTracePending.continuation.yield(())
                try await serveEvent(frameMarker)
                // Wait for control-side validation without requiring more QUIC stream credit
                // while the older request is still held open.
                var acceptedReplies = currentReplyAccepted.stream.makeAsyncIterator()
                guard await acceptedReplies.next() != nil else { throw CancellationError() }
                try await ClusterWorkerEventsWire.serve(on: delayedStreamTrace, marker: streamMarker, session: session, handler: reply)
                try await serveEvent(frameMarker)

                try await omitReply(frameMarker)
                try await serveEvent(frameMarker)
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
        XCTAssertThrowsError(try session.requireSecretWorker()) {
            XCTAssertEqual($0 as? ClusterNodeSessionError, .versionSkew)
        }
        let legacyVersioned = try await session.readMeasuredCompatibleCapacity(timeout: timeout)
        XCTAssertEqual(legacyVersioned.report.productVersion, HostwrightIdentity.version)
        XCTAssertEqual(try legacyVersioned.report.sessionMode(), .operational)
        XCTAssertNotNil(session.sampleAcceptedHeartbeat(legacyVersioned, at: nil))
        XCTAssertNoThrow(try session.requireSecretWorker())

        let received = try await session.readMeasuredCompatibleCapacity(timeout: timeout)
        XCTAssertEqual(received.report, report)
        XCTAssertEqual(try received.report.sessionMode(), .observationOnly)
        XCTAssertNil(session.sampleAcceptedHeartbeat(received, at: nil))
        XCTAssertNil(session.sampleAcceptedHeartbeat(legacyVersioned, at: nil))
        XCTAssertThrowsError(try session.requireSecretWorker()) {
            XCTAssertEqual($0 as? ClusterNodeSessionError, .versionSkew)
        }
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
        if case .page = try await session.collectEvents(query, timeout: timeout) {
            XCTFail("The older traced response must preserve the exact worker integrity result.")
        }
        async let delayed = session.collectEvents(query, timeout: timeout)
        // Unblock the worker before Swift joins the delayed request on early exit.
        defer { currentReplyAccepted.continuation.finish() }
        let pending = try await withQUICTimeout(timeout) {
            var pending = streamTracePending.stream.makeAsyncIterator()
            return await pending.next()
        }
        guard pending != nil else {
            try await serving.value
            return XCTFail("The worker ended before holding the legacy reply.")
        }
        let currentQuery = ClusterWorkerEventsQuery(targetNodeUUID: report.capacity.nodeID, after: nil)
        guard case .cursorIntegrityMismatch = try await session.collectEvents(currentQuery, timeout: timeout) else {
            return XCTFail("The current-format response must preserve the worker integrity result.")
        }
        currentReplyAccepted.continuation.yield(())
        do {
            _ = try await delayed
            XCTFail("A delayed older reply must be refused after the session verifies the current format.")
        } catch ClusterWorkerEventsWire.TraceUnavailable.noReply {}
        _ = try await session.collectEvents(query, timeout: timeout)
        do {
            _ = try await session.collectEvents(query, timeout: timeout)
            XCTFail("A session with a verified current format cannot fall back on a missing reply.")
        } catch ClusterWorkerEventsWire.TraceUnavailable.noReply {}
        _ = try await session.collectEvents(query, timeout: timeout)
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

private actor RunLinkAttempts {
    private(set) var requests: [UUID] = []

    func isFirst(_ request: UUID) -> Bool {
        requests.append(request)
        return requests.count == 1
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
