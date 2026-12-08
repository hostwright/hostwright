import Foundation
@testable import HostwrightCluster
import HostwrightControlPlane
import HostwrightCore
import HostwrightManifest
import HostwrightObservability
import HostwrightReconciler
@testable import HostwrightState
import Synchronization
import XCTest
@testable import HostwrightDaemon

final class DaemonClusterServiceRelayTests: XCTestCase {
    func testRelayUsesExactSourceAssignmentAndClosesBothStreamsOnRevocation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-star-relay-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let measurement = try await ClusterRelayLoopbackMeasurement.start(in: root, testBundle: Bundle(for: Self.self))
        let measurementStreams = measurement == nil ? 0 : ClusterRelayLoopbackMeasurement.streams
        func makeStore(_ name: String) throws -> SQLiteStateStore {
            let store = SQLiteStateStore(path: root.appendingPathComponent(name + ".sqlite").path)
            try store.migrate()
            return store
        }
        let control = try makeStore("control")
        let sourceStore = try makeStore("source")
        let destinationStore = try makeStore("destination")
        let workers = try MeasuredWorkerLink.makeWorkers(controlStore: control, count: 2)
        let source = workers[0], destination = workers[1]
        let authority = source.authority
        let repository = ClusterWorkerRemovalRepository(store: control)
        let roster = ClusterNodeRepository(store: control)
        let links = DaemonClusterControlLinks()
        let controlAudit = TamperEvidentAuditTrail(store: control, keyStore: InMemoryAuditSigningKeyStore())
        let sourceAudit = TamperEvidentAuditTrail(store: sourceStore, keyStore: InMemoryAuditSigningKeyStore())
        let destinationAudit = TamperEvidentAuditTrail(store: destinationStore, keyStore: InMemoryAuditSigningKeyStore())
        let relay = DaemonClusterServiceRelay(store: control, links: links, auditRecorder: controlAudit)
        let journal = ClusterInitialUpJournal(store: control)
        let transport = Mutex<ClusterQUICLink?>(nil)
        let opened = Mutex(0)
        let readiness = Mutex([ClusterGatewayReadinessUpdate]())
        let destinationHealthy = Mutex(true)
        let destinationClosed = expectation(description: "Both destination relays closed")
        destinationClosed.expectedFulfillmentCount = 2
        let controllerClosed = expectation(description: "All controller relay handlers returned")
        controllerClosed.expectedFulfillmentCount = 6 + measurementStreams
        let project = UUID(), operation = UUID()
        let replica = ClusterReplicaPlacement(serviceName: "api", replicaIndex: 0, nodeUUID: destination.workerID, epoch: 1)
        let placement = try XCTUnwrap(UUID(uuidString: replica.placementID(projectUUID: project)))
        let map = ClusterPlacementMap(projectUUID: project, replicas: [
            .init(serviceName: "frontend", replicaIndex: 0, nodeUUID: source.workerID, epoch: 1), replica,
        ])
        let measurementPort = measurement.map { _ in ", {target: \(ClusterRelayLoopbackMeasurement.servicePort), protocol: tcp}" } ?? ""
        let manifest = try ManifestValidator.validated("""
            version: 3
            project: relay
            services:
              frontend:
                image: local/frontend:latest
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
              api:
                image: local/api:latest
                ports: [{target: 8080, protocol: tcp}\(measurementPort)]
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
            """)
        let inputs = try ClusterAssignmentRecoveryInputs(
            canonicalManifest: ManifestCanonicalEncoder.encode(manifest),
            canonicalPlacementMapJSON: String(decoding: ControlPlaneCanonicalJSON.encode(map), as: UTF8.self)
        )
        let digest = String(repeating: "a", count: 64)
        let bindings = try Dictionary(uniqueKeysWithValues: workers.map {
            ($0.workerID, try ClusterAssignmentOffer(
                assignmentUUID: UUID(), projectUUID: project, generation: 1, fencingToken: UUID(), inputs: inputs
            ).confirmed(nodePlanSHA256: digest))
        })
        let otherProject = UUID(), otherOperation = UUID()
        let otherMap = ClusterPlacementMap(projectUUID: otherProject, replicas: map.replicas)
        let otherPlacement = try XCTUnwrap(UUID(uuidString: replica.placementID(projectUUID: otherProject)))
        let otherInputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: inputs.canonicalManifest,
            canonicalPlacementMapJSON: String(decoding: ControlPlaneCanonicalJSON.encode(otherMap), as: UTF8.self))
        let otherBindings = try Dictionary(uniqueKeysWithValues: workers.map {
            ($0.workerID, try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: otherProject,
                generation: 1, fencingToken: UUID(), inputs: otherInputs).confirmed(nodePlanSHA256: digest))
        })
        let sourceBinding = try XCTUnwrap(bindings[source.workerID])
        let destinationBinding = try XCTUnwrap(bindings[destination.workerID])
        let payload = Data([0x01, 0xfa, 0x00])
        let otherPayload = Data([0x02, 0x00, 0xff])

        func register(
            _ worker: MeasuredWorkerLink, _ session: ClusterEnrolledHeartbeat.ControlSession, _ timeout: Duration
        ) async throws -> (DaemonClusterControlLinks.Link, ClusterNodeRepository.PlacementPin) {
            let entry = DaemonClusterControlLinks.Link(
                target: .init(nodeUUID: worker.workerID, address: "127.0.0.1:4431", serverSHA256: session.worker.certificateSHA256),
                authority: authority, session: session
            )
            let report = try await DaemonClusterHeartbeats.registerMeasuredLink(
                entry, repository: repository, roster: roster, links: links, events: control.events, timeout: timeout
            )
            let node = try XCTUnwrap(roster.load(nameOrUUID: worker.workerID.uuidString))
            let pin = ClusterNodeRepository.PlacementPin(
                name: node.name, metadataDigest: try XCTUnwrap(node.placementMetadataDigest()), report: report
            )
            return (entry, pin)
        }

        try await source.withTransport(workerStore: sourceStore, gatewayReadiness: { update, _, _, authorize in
            try authorize()
            readiness.withLock { $0.append(update) }
        }, registerWorkerRelay: { link, _, authorize in
            try authorize()
            transport.withLock { $0 = link }
            return { transport.withLock { if $0 === link { $0 = nil } } }
        }, workerExecutionAudit: sourceAudit) { sourceSession, timeout, _, _ in
            let (sourceLink, sourcePin) = try await register(source, sourceSession, timeout)
            sourceSession.receiveServiceRelays { stream in
                defer { controllerClosed.fulfill() }
                try await relay.serve(stream, from: sourceLink)
            }

            try await destination.withSession(workerStore: destinationStore, collectReadiness: { request, _ in
                let timestamp = try Int64(ClusterEnrolledLinkHandshake.milliseconds())
                let ready = destinationHealthy.withLock { $0 }
                return request.targets.map { target in
                    ClusterDependencyFact(clusterOperationUUID: request.operationUUID, target: target,
                        sequence: ready ? 1 : 2, state: ready ? .ready : .unavailable,
                        observedAtMilliseconds: timestamp, resourceUUID: ready ? UUID() : nil, restartVerified: nil)
                }
            }, serviceStream: { request, _, requireLive in
                try requireLive()
                let isOtherProject = request.target.binding.projectUUID == otherProject
                XCTAssertEqual(request.target.binding, isOtherProject ? otherBindings[destination.workerID] : destinationBinding)
                XCTAssertEqual(request.target.targets.map(\.placementID), [isOtherProject ? otherPlacement : placement])
                XCTAssertEqual(request.sourceNodeUUID, source.workerID)
                XCTAssertEqual(request.serviceName, "api")
                if let measurement, !isOtherProject, request.port == ClusterRelayLoopbackMeasurement.servicePort {
                    let socket = try await DaemonClusterServiceSocket.connect(to: "127.0.0.1", port: measurement.probePort,
                        deadline: .now + .seconds(8))
                    return { stream in
                        try await destinationStore.events.withServiceTunnel(
                            operationUUID: request.target.operationUUID, nodeUUID: request.target.targetNodeUUID
                        ) {
                            try await socket.forward(stream: stream, revalidate: requireLive)
                        }
                    }
                }
                XCTAssertEqual(request.port, 8080)
                opened.withLock { $0 += 1 }
                return { stream in
                    defer { if !isOtherProject { destinationClosed.fulfill() } }
                    try await destinationStore.events.withServiceTunnel(
                        operationUUID: request.target.operationUUID, nodeUUID: request.target.targetNodeUUID
                    ) {
                        let received = try await stream.receive(minimumBytes: payload.count, maximumBytes: payload.count)
                        XCTAssertEqual(received, payload)
                        try await stream.send(isOtherProject ? otherPayload : payload, priority: .bulk)
                        do {
                            let end = try await stream.receive()
                            XCTAssertNil(end)
                            try await stream.finishSending()
                        } catch {}
                    }
                }
            }, workerExecutionAudit: destinationAudit) { destinationSession, destinationTimeout in
                let (_, destinationPin) = try await register(destination, destinationSession, destinationTimeout)
                _ = try journal.begin(
                    operation: operation, project: project, planSHA256: digest, inputs: inputs,
                    options: .init(authority: authority, subject: "relay-test", timeoutSeconds: 30, parallelism: 1),
                    assignments: bindings, placementPins: [source.workerID: sourcePin, destination.workerID: destinationPin],
                    authority: authority
                )
                for worker in workers {
                    try journal.record(operation: operation, project: project, node: worker.workerID,
                                       outcome: .init(status: .executed, result: "succeeded"), authority: authority)
                }

                _ = try journal.begin(operation: otherOperation, project: otherProject, planSHA256: digest, inputs: otherInputs,
                    options: .init(authority: authority, subject: "relay-test", timeoutSeconds: 30, parallelism: 1),
                    assignments: otherBindings, placementPins: [source.workerID: sourcePin, destination.workerID: destinationPin],
                    authority: authority)
                for worker in workers {
                    try journal.record(operation: otherOperation, project: otherProject, node: worker.workerID,
                                       outcome: .init(status: .executed, result: "succeeded"), authority: authority)
                }

                let publisher = DaemonClusterGatewayReadiness(store: control, links: links, auditRecorder: controlAudit)
                XCTAssertEqual(Set(try journal.deployedProjects(after: nil, authority: authority)), [project, otherProject])
                try await publisher.publish(project: project, authority: authority, sequence: 1)
                let initial = try XCTUnwrap(readiness.withLock { $0.last })
                XCTAssertEqual(initial.binding, sourceBinding)
                XCTAssertEqual(initial.placements, [placement])
                destinationHealthy.withLock { $0 = false }
                try await publisher.publish(project: project, authority: authority, sequence: 2)
                let withdrawn = try XCTUnwrap(readiness.withLock { $0.last })
                XCTAssertEqual(withdrawn.sequence, 2)
                XCTAssertTrue(withdrawn.placements.isEmpty)

                let workerLink = try XCTUnwrap(transport.withLock { $0 })
                @Sendable func open(_ assignment: UUID, _ port: UInt16, other: Bool = false) async throws -> ClusterQUICStream {
                    let request = ClusterServiceRelayWire.Request(
                        requestUUID: UUID(), projectUUID: other ? otherProject : project, operationUUID: other ? otherOperation : operation,
                        sourceAssignmentUUID: assignment, destinationNodeUUID: destination.workerID,
                        placementID: other ? otherPlacement : placement, service: "api", port: port, release: HostwrightIdentity.version
                    )
                    let audit = ClusterExecutionWireAudit(
                        recorder: sourceAudit, subject: source.workerID.uuidString.lowercased(), side: .worker
                    )
                    let relay = try await DaemonClusterServiceRelay.open(request, on: workerLink, audit: audit, authorize: {})
                    XCTAssertEqual(relay.operationUUID, other ? otherOperation : operation)
                    return relay.stream
                }

                for (assignment, port) in [(UUID(), UInt16(8080)), (sourceBinding.assignmentUUID, UInt16(8081))] {
                    do {
                        let refused = try await withQUICTimeout(timeout) { try await open(assignment, port) }
                        refused.cancel()
                        XCTFail("Invalid relay reached the destination worker.")
                    } catch {
                        XCTAssertNotEqual(error as? ClusterQUICLinkError, .timedOut)
                    }
                }
                do {
                    let refused = try await withQUICTimeout(timeout) { try await open(sourceBinding.assignmentUUID, 8080, other: true) }
                    refused.cancel()
                    XCTFail("A source assignment from another project reached the destination.")
                } catch {
                    XCTAssertNotEqual(error as? ClusterQUICLinkError, .timedOut)
                }
                XCTAssertEqual(opened.withLock { $0 }, 0)

                try await withQUICTimeout(timeout) {
                    let stream = try await open(sourceBinding.assignmentUUID, 8080)
                    defer { stream.cancel() }
                    let otherAssignment = try XCTUnwrap(otherBindings[source.workerID]?.assignmentUUID)
                    let otherStream = try await open(otherAssignment, 8080, other: true)
                    defer { otherStream.cancel() }
                    try await otherStream.send(payload, priority: .bulk)
                    try await otherStream.finishSending()
                    let otherEcho = try await otherStream.receive(minimumBytes: otherPayload.count, maximumBytes: otherPayload.count)
                    XCTAssertEqual(otherEcho, otherPayload)
                    try await stream.send(payload, priority: .bulk)
                    try await stream.finishSending()
                    let echo = try await stream.receive(minimumBytes: payload.count, maximumBytes: payload.count)
                    XCTAssertEqual(echo, payload)
                    let end = try await stream.receive()
                    XCTAssertNil(end)
                }
                if let measurement {
                    destinationHealthy.withLock { $0 = true }
                    try await publisher.publish(project: project, authority: authority, sequence: 3)
                    try await measurement.run {
                        try await open(sourceBinding.assignmentUUID, ClusterRelayLoopbackMeasurement.servicePort)
                    }
                }
                try await withQUICTimeout(timeout) {
                    let stream = try await open(sourceBinding.assignmentUUID, 8080)
                    defer { stream.cancel() }
                    try await stream.send(payload, priority: .bulk)
                    let echo = try await stream.receive(minimumBytes: payload.count, maximumBytes: payload.count)
                    XCTAssertEqual(echo, payload)
                    let (_, fenced) = try links.revoke(source.workerID, authority: authority, operation: UUID(), repository: repository)
                    XCTAssertNotNil(fenced)
                    do {
                        let end = try await stream.receive()
                        XCTAssertNil(end)
                    } catch {}
                }
                await self.fulfillment(of: [destinationClosed, controllerClosed], timeout: 5)
                XCTAssertEqual(opened.withLock { $0 }, 3)
            }
        }
        func records(_ trail: TamperEvidentAuditTrail, reason: String? = nil) throws -> [AuditRecord] {
            let export = try trail.exportVerified()
            XCTAssertEqual(try TamperEvidentAuditTrail.verifyExport(export).health, .healthy)
            return try JSONDecoder().decode(AuditExportBundle.self, from: export).records.map(\.record)
                .filter { reason == nil || $0.reasonCode == reason }
        }
        let denials = try control.events.loadAll().filter { $0.type == ClusterEventKind.serviceStreamDenied.rawValue }
        XCTAssertEqual(denials.count, 3)
        for denial in denials {
            XCTAssertEqual(denial.severity, .warning)
            let event = try XCTUnwrap(ClusterEventPayload.decode(denial))
            XCTAssertEqual(event.nodeUUID, authority.controlNodeUUID)
            XCTAssertNotEqual(event.clusterOperationUUID, operation)
            XCTAssertNotEqual(event.clusterOperationUUID, otherOperation)
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(denial.payloadJSONRedacted.utf8)) as? [String: String])
            XCTAssertEqual(Set(payload.keys), ["nodeUUID", "clusterOperationUUID"])
        }
        let openedOnControl = try records(controlAudit, reason: "cluster.link.service-open.opened")
        let openedOnDestination = try records(destinationAudit, reason: "cluster.link.service-open.opened")
        XCTAssertEqual(openedOnControl.count, 3 + measurementStreams)
        XCTAssertEqual(Set(openedOnControl.compactMap(\.requestID)).count, 3 + measurementStreams)
        XCTAssertEqual(openedOnControl.map(\.requestID), openedOnDestination.map(\.requestID))
        XCTAssertEqual(openedOnControl.map(\.operationRef), openedOnDestination.map(\.operationRef))
        XCTAssertEqual(openedOnControl.map(\.payloadDigest), openedOnDestination.map(\.payloadDigest))
        let sourceOpens = try records(sourceAudit, reason: "cluster.relay.service-open.opened")
        let controlRelays = try records(controlAudit, reason: "cluster.relay.service-open.opened")
        XCTAssertEqual(controlRelays.count, 3 + measurementStreams)
        XCTAssertEqual(sourceOpens.map(\.requestID), controlRelays.map(\.requestID))
        XCTAssertEqual(sourceOpens.map(\.operationRef), controlRelays.map(\.operationRef))
        XCTAssertEqual(sourceOpens.map(\.payloadDigest), controlRelays.map(\.payloadDigest))
        XCTAssertEqual(Set(controlRelays.compactMap(\.requestID)), Set(openedOnDestination.compactMap(\.requestID)))
        XCTAssertEqual(Set(controlRelays.map(\.subjectID)), [source.workerID.uuidString.lowercased()])
        let proofRequest = try XCTUnwrap(try XCTUnwrap(sourceOpens.first).requestID)
        let sourceSubject = source.workerID.uuidString.lowercased()
        let target = "cluster.node.\(destination.workerID.uuidString.lowercased())"
        for (trail, expectedReasons, subject) in [
            (sourceAudit, ["cluster.relay.service-open.issued", "cluster.relay.service-open.opened"], sourceSubject),
            (controlAudit, ["cluster.relay.service-open.accepted", "cluster.link.service-open.issued",
                            "cluster.link.service-open.opened", "cluster.relay.service-open.opened"], sourceSubject),
            (destinationAudit, ["cluster.link.service-open.accepted", "cluster.link.service-open.opened"],
             authority.controlNodeUUID.uuidString.lowercased()),
        ] {
            let proofRecords = try records(trail).filter { $0.requestID == proofRequest }
            XCTAssertEqual(proofRecords.map(\.reasonCode), expectedReasons)
            XCTAssertEqual(Set(proofRecords.map(\.subjectID)), [subject])
            XCTAssertEqual(Set(proofRecords.map(\.target)), [target])
            for record in proofRecords {
                XCTAssertEqual(record.planRef == nil, record.reasonCode.hasPrefix("cluster.relay."))
            }
        }
        for store in [control, destinationStore] {
            let records = try store.events.loadAll().filter {
                $0.type == ClusterEventKind.tunnelOpened.rawValue || $0.type == ClusterEventKind.tunnelClosed.rawValue
            }
            for kind in [ClusterEventKind.tunnelOpened, .tunnelClosed] {
                let events = records.filter { $0.type == kind.rawValue }.compactMap(ClusterEventPayload.decode)
                XCTAssertEqual(Set(events.map(\.nodeUUID)), [destination.workerID])
                XCTAssertEqual(events.count { $0.clusterOperationUUID == operation }, 2 + measurementStreams)
                XCTAssertEqual(events.count { $0.clusterOperationUUID == otherOperation }, 1)
                XCTAssertEqual(events.count, 3 + measurementStreams)
            }
        }
        let published = try records(controlAudit, reason: "cluster.readiness.gateway-update.acknowledged")
        let applied = try records(sourceAudit, reason: "cluster.readiness.gateway-update.applied")
        XCTAssertEqual(published.count, measurement == nil ? 2 : 3)
        XCTAssertEqual(published.map(\.requestID), applied.map(\.requestID))
        XCTAssertEqual(published.map(\.operationRef), applied.map(\.operationRef))
        XCTAssertEqual(published.map(\.payloadDigest), applied.map(\.payloadDigest))
    }
}
