import Darwin
import Foundation
import HostwrightCluster
import HostwrightControlPlane
import HostwrightCore
import HostwrightManifest
@testable import HostwrightNetworkHelperCore
import HostwrightReconciler
import HostwrightRuntime
@testable import HostwrightState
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
            """)
        let local = ClusterReplicaPlacement(serviceName: "client", replicaIndex: 0, nodeUUID: worker, epoch: 1)
        let remote = ClusterReplicaPlacement(serviceName: "api", replicaIndex: 0, nodeUUID: destination, epoch: 2)
        let sibling = ClusterReplicaPlacement(serviceName: "api", replicaIndex: 1, nodeUUID: destination, epoch: 2)
        let map = ClusterPlacementMap(projectUUID: project, replicas: [local, remote, sibling])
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

        let ready = try XCTUnwrap(UUID(uuidString: sibling.placementID(projectUUID: project)))
        try await enrolled.withTransport(workerStore: store, gatewayReadiness: { update, link, _, requireLive in
            try gateway.updateReadiness(update, on: link, authorize: requireLive)
        }, registerWorkerRelay: { link, _, requireLive in
            gateway.register(link, authorize: requireLive)
        }) { session, timeout, _, _ in
            let handoff = try target()
            XCTAssertThrowsError(try gateway.requireReadyRoute(handoff))
            func update(sequence: UInt64, placements: Set<UUID>, operationID: UUID? = nil) -> ClusterGatewayReadinessUpdate {
                .init(targetNodeUUID: worker, operationUUID: operationID ?? operation, binding: binding, sequence: sequence,
                      validForMilliseconds: 10_000, placements: placements)
            }
            let exact = update(sequence: 1, placements: [ready])
            for invalid in [update(sequence: 1, placements: [UUID()]), update(sequence: 1, placements: [ready], operationID: UUID())] {
                do {
                    try await session.publishGatewayReadiness(invalid, timeout: timeout, authorize: {})
                    XCTFail("The worker accepted an invalid readiness scope.")
                } catch {}
            }
            try await session.publishGatewayReadiness(exact, timeout: timeout, authorize: {})
            XCTAssertEqual(gateway.readyPlacements(for: binding), [ready])
            try gateway.requireReadyRoute(handoff)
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
        }
    }
}
