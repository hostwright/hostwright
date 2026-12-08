import CryptoKit
import Darwin
import Foundation
import HostwrightCluster
import HostwrightControlPlane
import HostwrightCore
import HostwrightManifest
import HostwrightObservability
@testable import HostwrightNetworkHelperCore
import HostwrightReconciler
import HostwrightRuntime
@testable import HostwrightState
import Synchronization
import XCTest
@testable import HostwrightDaemon

final class DaemonClusterWorkerGatewayTests: XCTestCase {
    func testGatewayRequiresCurrentAssignmentAndExactDNSPortReservation() async throws {
        try await exerciseGateway(toControl: false)
    }

    func testGatewayAcceptsFreshControlPlacementThroughTheSameReservationFence() async throws {
        try await exerciseGateway(toControl: true)
    }

    private func exerciseGateway(toControl: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-gateway-scope-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SQLiteStateStore(path: root.appendingPathComponent("state.sqlite").path)
        try store.migrate()
        let controlStore = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        try controlStore.migrate()
        let enrolled = try MeasuredWorkerLink(controlStore: controlStore)
        let membership = enrolled.authority
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let project = UUID(), worker = enrolled.workerID, control = membership.controlNodeUUID, cluster = membership.clusterUUID
        let destination = toControl ? control : UUID()
        let dns = UUID(), fence = UUID(), operation = UUID()
        let digest = String(repeating: "a", count: 64)
        let projectID = "project-gateway"
        let address = "192.0.2.10"
        func key(_ uuid: UUID) -> String { uuid.uuidString.lowercased() }
        try store.withValidatedConnection {
            try $0.run("""
                INSERT INTO cluster_membership (singleton, cluster_uuid, node_uuid, control_node_uuid, ca_certificate_sha256,
                    certificate_generation, membership_epoch) VALUES (1, ?, ?, ?, ?, ?, ?)
                """, bindings: [.text(key(cluster)), .text(key(worker)), .text(key(control)), .text(membership.authoritySHA256),
                    .int64(membership.authorityGeneration), .int64(membership.membershipEpoch)])
        }
        let authority = try ClusterWorkerAssignmentAuthority(
            clusterUUID: cluster, nodeUUID: worker, controlNodeUUID: control, caSHA256: membership.authoritySHA256,
            certificateGeneration: membership.authorityGeneration, membershipEpoch: membership.membershipEpoch,
            controlRelease: HostwrightIdentity.version,
            expiresAt: Date().addingTimeInterval(60)
        )
        let manifest = try ManifestValidator.validated("""
            version: 3
            project: gateway
            networks:
              application: {}
            ingress:
              public:
                port: 9090
                routes:
                  - {hostname: edge.internal, pathPrefix: /, methods: [POST], targetService: edge, targetPort: 80}
            services:
              client:
                image: local/client:latest
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
              api:
                image: local/api:latest
                replicas: 2
                ports: [{target: 8080, protocol: tcp}]
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
              edge:
                image: local/edge:latest
                replicas: 2
                networks: [application]
                ports: [{target: 80, protocol: tcp}]
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
            """)
        let local = ClusterReplicaPlacement(serviceName: "client", replicaIndex: 0, nodeUUID: worker, epoch: 1)
        let remote = ClusterReplicaPlacement(serviceName: "api", replicaIndex: 0, nodeUUID: destination, epoch: 2)
        let sibling = ClusterReplicaPlacement(serviceName: "api", replicaIndex: 1, nodeUUID: destination, epoch: 2)
        let edge = ClusterReplicaPlacement(serviceName: "edge", replicaIndex: 0, nodeUUID: destination, epoch: 2)
        let otherEdge = ClusterReplicaPlacement(serviceName: "edge", replicaIndex: 1, nodeUUID: destination, epoch: 2)
        let map = ClusterPlacementMap(projectUUID: project, replicas: [local, remote, sibling, edge, otherEdge])
        let inputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: ManifestCanonicalEncoder.encode(manifest),
            canonicalPlacementMapJSON: String(decoding: try ControlPlaneCanonicalJSON.encode(map), as: UTF8.self))
        let offer = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: project, generation: 1, fencingToken: fence, inputs: inputs)
        let node = try LifecyclePlanNode(
            key: "create-client", action: .create, serviceName: "client", resourceIdentifier: "fixture-client",
            resourceUUID: key(UUID()), resourceGeneration: 1, fencingToken: key(fence),
            clusterPlacement: .init(nodeUUID: worker, placementID: XCTUnwrap(UUID(uuidString: local.placementID(projectUUID: project))), epoch: 1)
        )
        let plan = try LifecyclePlan(
            command: .up, projectID: projectID, projectName: "gateway", projectResourceUUID: key(project),
            projectGeneration: 1, providerID: .appleContainerization, providerGeneration: 1, manifestSHA256: inputs.manifestSHA256,
            observationSHA256: digest, capabilitySHA256: digest, nodes: [node],
            clusterScope: .init(nodeUUID: worker, assignmentGeneration: 1, placementMapSHA256: inputs.placementMapSHA256,
                                fencingToken: fence, operationUUID: operation, remoteGates: [])
        )
        let binding = try offer.confirmed(nodePlanSHA256: plan.planSHA256)
        let intent = try LifecycleSagaExecutor.acceptedWorkerIntent(plan)
        let journal = ClusterWorkerAssignmentJournal(store: store)
        XCTAssertEqual(try journal.accept(binding, inputs: inputs, operationUUID: operation, authority: authority, intent: intent), .accepted)
        try store.desiredStates.registerProjectForAdmission(.init(
            id: projectID, name: "gateway", manifestPath: nil, manifestHash: inputs.manifestSHA256, createdAt: timestamp,
            updatedAt: timestamp, resourceUUID: key(project), manifestVersion: HostwrightContractVersions.manifest,
            mutationProvider: plan.providerID.rawValue, providerGeneration: 1
        ))
        try store.withValidatedConnection {
            try $0.run("""
                INSERT INTO network_dns_instances (id, project_uuid, generation, provider_id, provider_generation, fencing_token,
                    desired_sha256, observed_sha256, lifecycle_state, finalizer_state, last_ready_record_sha256, operation_group_id)
                    VALUES (?, ?, 1, ?, 1, ?, ?, ?, 'available', 'active', ?, ?)
                """, bindings: [
                    .text(key(dns)), .text(key(project)), .text(plan.providerID.rawValue), .text(intent.fencingToken),
                    .text(digest), .text(digest), .text(digest), .text(intent.id)
                ])
            try $0.run("""
                INSERT INTO network_port_reservations (id, project_uuid, resource_uuid, service_name, generation,
                    provider_id, provider_generation, fencing_token, bind_address, host_port, container_port, protocol, allocation_kind,
                    desired_sha256, observed_sha256, lifecycle_state, finalizer_state, operation_group_id, created_at, updated_at)
                    VALUES (?, ?, ?, ?, 1, ?, 1, ?, ?, 8080, 8080, 'tcp', 'fixed', ?, ?, 'active', 'active', ?, ?, ?)
                """, bindings: [
                    .text(key(UUID())), .text(key(project)), .text(key(dns)), .text("host-access:\(address):8080/tcp"),
                    .text(plan.providerID.rawValue), .text(intent.fencingToken), .text(address), .text(digest), .text(digest),
                    .text(intent.id), .text(timestamp), .text(timestamp)
                ])
        }
        let gateway = DaemonClusterWorkerGateway(store: store)
        let dnsFence = try XCTUnwrap(UUID(uuidString: intent.fencingToken))
        func target(
            assignment: UUID = binding.assignmentUUID, node: UUID = destination, port: UInt16 = 8080,
            generation: Int = 1, fence: UUID = dnsFence, address: String = address
        ) throws -> NetworkHelperSocketHandoffTarget {
            try .init(projectUUID: project, assignmentUUID: assignment, nodeUUID: node, serviceName: "api", port: port,
                gateway: .init(dnsUUID: dns, generation: generation, fencingToken: fence, listenAddress: address))
        }

        let (request, accepted) = try gateway.route(target())
        XCTAssertEqual(accepted.binding, binding)
        XCTAssertEqual(request.operationUUID, operation)
        XCTAssertEqual(request.placementID.uuidString.lowercased(), remote.placementID(projectUUID: project))
        for denied in [
            try target(assignment: UUID()), try target(node: worker), try target(node: UUID()), try target(port: 8081),
            try target(generation: 2), try target(fence: UUID()), try target(address: "192.0.2.11"),
        ] {
            XCTAssertThrowsError(try gateway.route(denied)) { XCTAssertEqual($0 as? ClusterEnrolledLinkError, .unauthorizedPeer) }
        }

        let firstRequest = try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-000000000000"))
        let secondRequest = try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-000000000001"))
        func ingressTarget(request: UUID, method: String = "POST", hostname: String = "edge.internal",
                           deadline: Int64? = nil) throws -> NetworkHelperSocketHandoffTarget {
            try .init(requestUUID: request, projectUUID: project, assignmentUUID: binding.assignmentUUID, nodeUUID: destination, serviceName: "edge", port: 80,
                socketKind: .ingressUpstream, ingress: .init(dnsUUID: dns, generation: 1, fencingToken: dnsFence,
                    listenerName: "public", hostname: hostname, pathPrefix: "/", protocolName: .http, method: method,
                    waitsForConnection: true, connectionDeadlineMilliseconds: deadline))
        }
        let ingress = try ingressTarget(request: firstRequest)
        let otherIngress = try ingressTarget(request: secondRequest)
        let ingressReady = try XCTUnwrap(UUID(uuidString: edge.placementID(projectUUID: project)))
        let otherIngressReady = try XCTUnwrap(UUID(uuidString: otherEdge.placementID(projectUUID: project)))
        let ingressRequest = try gateway.route(ingress).0
        XCTAssertEqual(ingressRequest.placementID, ingressReady)
        XCTAssertEqual(ingressRequest.port, 80)
        XCTAssertThrowsError(try gateway.route(ingressTarget(request: firstRequest, method: "GET")))
        XCTAssertThrowsError(try gateway.route(ingressTarget(request: firstRequest, hostname: "foreign.internal")))

        let ready = try XCTUnwrap(UUID(uuidString: sibling.placementID(projectUUID: project)))
        try await enrolled.withTransport(workerStore: store, gatewayReadiness: { update, link, _, requireLive in
            try gateway.updateReadiness(update, on: link, authorize: requireLive)
        }, registerWorkerRelay: { link, _, requireLive in
            gateway.register(link, authorize: requireLive)
        }) { session, timeout, _, _ in
            let handoff = try target()
            XCTAssertThrowsError(try gateway.requireReadyRoute(handoff))
            XCTAssertThrowsError(try gateway.requireReadyRoute(ingress))
            func update(sequence: UInt64, placements: Set<UUID>, operationID: UUID? = nil) -> ClusterGatewayReadinessUpdate {
                .init(targetNodeUUID: worker, operationUUID: operationID ?? operation, binding: binding, sequence: sequence,
                      validForMilliseconds: 10_000, placements: placements)
            }
            let exact = update(sequence: 1, placements: [ready, ingressReady])
            for invalid in [update(sequence: 1, placements: [UUID()]), update(sequence: 1, placements: [ready], operationID: UUID())] {
                do {
                    try await session.publishGatewayReadiness(invalid, timeout: timeout, authorize: {})
                    XCTFail("The worker accepted an invalid readiness scope.")
                } catch {}
            }
            try await session.publishGatewayReadiness(exact, timeout: timeout, authorize: {})
            XCTAssertEqual(gateway.readyPlacements(for: binding), [ready, ingressReady])
            try gateway.requireReadyRoute(handoff)
            try gateway.requireReadyRoute(ingress)
            XCTAssertThrowsError(try gateway.requireReadyRoute(handoff, at: .now + .seconds(11)))

            let queue = NetworkHelperSocketHandoffQueue()
            func enqueue(_ target: NetworkHelperSocketHandoffTarget) throws -> Int32 {
                var descriptors: [Int32] = [-1, -1]
                guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
                    throw NetworkHelperSocketHandoffError.invalidSocket
                }
                let socket = NetworkHelperReceivedSocket(target: target, descriptor: descriptors[1])
                do {
                    try queue.insert(socket) {}
                    return descriptors[0]
                } catch {
                    Darwin.close(descriptors[0])
                    throw error
                }
            }
            let retiredPeer = try enqueue(handoff)
            defer { Darwin.close(retiredPeer) }
            try await session.publishGatewayReadiness(update(sequence: 2, placements: []), timeout: timeout, authorize: {})
            XCTAssertTrue(gateway.readyPlacements(for: binding).isEmpty)
            do {
                try await session.publishGatewayReadiness(exact, timeout: timeout, authorize: {})
                XCTFail("Retired readiness reopened the route.")
            } catch {}
            XCTAssertThrowsError(try gateway.requireReadyRoute(handoff))

            let refused = expectation(description: "Queued route checked after readiness withdrawal")
            let forwarded = expectation(description: "Freshly authorized route forwarded")
            let fresh = try target()
            let dispatcher = Task {
                await DaemonClusterGatewaySockets.dispatch(from: queue) { candidate in
                    do {
                        try gateway.requireReadyRoute(candidate)
                    } catch {
                        XCTAssertEqual(candidate, handoff)
                        refused.fulfill()
                        throw error
                    }
                } forward: { socket in
                    XCTAssertEqual(socket.target, fresh)
                    forwarded.fulfill()
                }
            }
            defer { dispatcher.cancel() }
            await fulfillment(of: [refused], timeout: 3)
            try await session.publishGatewayReadiness(update(sequence: 3, placements: [ready]), timeout: timeout, authorize: {})
            let freshPeer = try enqueue(fresh)
            defer { Darwin.close(freshPeer) }
            await fulfillment(of: [forwarded], timeout: 3)
            dispatcher.cancel()
            await dispatcher.value

            var byte: UInt8 = 0
            XCTAssertEqual(Darwin.recv(retiredPeer, &byte, 1, MSG_DONTWAIT), 0)
            XCTAssertEqual(Darwin.recv(freshPeer, &byte, 1, MSG_DONTWAIT), 0)
            try await session.publishGatewayReadiness(update(sequence: 4, placements: [ingressReady, otherIngressReady]), timeout: timeout, authorize: {})
            let post = Data("POST / HTTP/1.1\r\nHost: edge.internal\r\nContent-Length: 0\r\n\r\n".utf8)
            let response = Data("HTTP/1.1 204 No Content\r\n\r\n".utf8)
            let destinationOperation = UUID()
            let expectedPlacements = [ingress.requestUUID: ingressReady, otherIngress.requestUUID: otherIngressReady]
            let refusedRequest = try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-000000000002"))
            let attempted = Mutex<[UUID]>([])
            let receivedPosts = Mutex(0)
            session.receiveServiceRelays { stream in
                let (request, bytes, traced) = try await ClusterServiceRelayWire.receiveRequest(
                    on: stream, requiresTrace: session.requiresTracedOperations, authorize: session.requireUnfenced
                )
                XCTAssertEqual(request.sourceAssignmentUUID, binding.assignmentUUID)
                XCTAssertEqual(request.projectUUID, project)
                XCTAssertEqual(request.destinationNodeUUID, destination)
                XCTAssertEqual(request.port, 80)
                attempted.withLock { $0.append(request.requestUUID) }
                if request.requestUUID == refusedRequest {
                    XCTAssertEqual(request.placementID, ingressReady)
                    if toControl {
                        let unexpected = try? await stream.receive()
                        XCTAssertNil(unexpected)
                    }
                    stream.cancel()
                    return
                }
                XCTAssertEqual(request.placementID, expectedPlacements[request.requestUUID] ?? otherIngressReady)
                let reply = ClusterServiceRelayWire.Reply(requestUUID: request.requestUUID,
                    requestDigest: Data(SHA256.hash(data: bytes)), operationUUID: destinationOperation)
                try await stream.sendFrame(ControlPlaneCanonicalJSON.encode(reply), maximumPayloadBytes: ClusterServiceRelayWire.maximumReplyBytes)
                if traced { try await stream.traceServicePayload(operation: request.operationUUID) }
                let received = try await stream.receive(minimumBytes: post.count, maximumBytes: post.count)
                XCTAssertEqual(received, post)
                receivedPosts.withLock { $0 += 1 }
                try await stream.send(response, priority: .bulk)
                let end = try await stream.receive()
                XCTAssertNil(end)
                try await stream.finishSending()
            }

            for id in [firstRequest, secondRequest, refusedRequest] {
                let deadline = NetworkHelperConnectionHandler.monotonicMilliseconds() + 5_000
                let target = try ingressTarget(request: id, deadline: deadline)
                var pair = [Int32](repeating: -1, count: 2)
                guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
                    throw NetworkHelperSocketHandoffError.invalidSocket
                }
                let client = pair[0]
                let socket = NetworkHelperReceivedSocket(target: target, descriptor: pair[1])
                defer { Darwin.close(client) }
                let forwarding = Task { try await gateway.forward(socket) }
                defer { forwarding.cancel() }
                try NetworkHelperSocketHandoff.waitForIngressConnection(on: client, by: deadline)
                try NetworkHelperConnectionHandler.writeAll(descriptor: client, data: post, deadlineMilliseconds: deadline)
                XCTAssertEqual(Darwin.shutdown(client, SHUT_WR), 0)
                let echoed = try NetworkHelperConnectionHandler.readExact(
                    descriptor: client, byteCount: response.count, deadlineMilliseconds: deadline
                )
                XCTAssertEqual(echoed, response)
                try await forwarding.value
            }
            let attempts = attempted.withLock { $0 }
            XCTAssertEqual(attempts.prefix(3), [firstRequest, secondRequest, refusedRequest])
            XCTAssertEqual(attempts.count, 4)
            XCTAssertEqual(Set(attempts).count, 4)
            XCTAssertEqual(receivedPosts.withLock { $0 }, 3)
            let tunnelEvents = try store.events.loadAll().filter {
                ClusterEventPayload.decode($0)?.clusterOperationUUID == destinationOperation
            }
            XCTAssertEqual(tunnelEvents.map(\.type), [
                ClusterEventKind.tunnelOpened.rawValue, ClusterEventKind.tunnelClosed.rawValue,
                ClusterEventKind.tunnelOpened.rawValue, ClusterEventKind.tunnelClosed.rawValue,
                ClusterEventKind.tunnelOpened.rawValue, ClusterEventKind.tunnelClosed.rawValue,
            ])
        }
    }
}
