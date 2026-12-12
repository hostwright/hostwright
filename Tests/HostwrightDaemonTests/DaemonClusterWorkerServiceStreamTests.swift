import Darwin
import Foundation
@testable import HostwrightCluster
import HostwrightControlPlane
import HostwrightCore
import HostwrightManifest
import HostwrightReconciler
import HostwrightRuntime
@testable import HostwrightState
import Synchronization
import XCTest
@testable import HostwrightDaemon

final class DaemonClusterWorkerServiceStreamTests: XCTestCase {
    func testAuthenticatedServiceStreamRelaysServerFirstTCPAndPropagatesHalfClose() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-worker-service-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let control = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        let store = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        try control.migrate()
        try store.migrate()

        let worker = try MeasuredWorkerLink(controlStore: control)
        let tcp = try LoopbackService()
        let digest = String(repeating: "a", count: 64)
        let project = UUID()
        let deployed = ClusterReplicaPlacement(serviceName: "echo", replicaIndex: 0, nodeUUID: worker.workerID, epoch: 1)
        let sibling = ClusterReplicaPlacement(serviceName: "echo", replicaIndex: 1, nodeUUID: worker.workerID, epoch: 2)
        let manifest = try ManifestValidator.validated("""
            version: 3
            project: service-stream
            services:
              echo:
                image: local/echo:latest
                ports: ["\(tcp.port):\(tcp.port)"]
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
            """)
        let placementMap = ClusterPlacementMap(projectUUID: project, replicas: [deployed, sibling])
        let inputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: ManifestCanonicalEncoder.encode(manifest),
            canonicalPlacementMapJSON: String(decoding: ControlPlaneCanonicalJSON.encode(placementMap), as: UTF8.self))
        let binding = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: project, generation: 1,
            fencingToken: UUID(), inputs: inputs).confirmed(nodePlanSHA256: digest)
        let operation = UUID()
        let placement = try XCTUnwrap(UUID(uuidString: deployed.placementID(projectUUID: project)))
        let siblingID = try XCTUnwrap(UUID(uuidString: sibling.placementID(projectUUID: project)))
        let candidates = try [deployed, sibling].map { replica in
            try ClusterDependencyTarget(projectUUID: project, nodeUUID: worker.workerID,
                placementID: XCTUnwrap(UUID(uuidString: replica.placementID(projectUUID: project))),
                placementEpoch: replica.epoch, assignmentGeneration: binding.generation)
        }
        let sourceNode = worker.authority.controlNodeUUID
        let route = DaemonClusterControlGateway.Route(source: sourceNode, destinations: candidates, binding: binding, operation: operation)
        let links = DaemonClusterControlLinks()
        let client = DaemonClusterServiceClient(store: control, links: links)
        let calls = Mutex(0)
        let refusedPlacements = Mutex<[UUID]>([])
        let banner = Data([0x01, 0xff, 0x00])
        let upload = Data([0x02, 0x00, 0x30, 0xff])
        let port = tcp.port
        let linkWasFenced = Mutex(false)

        @Sendable func makeRequest(node: UUID = worker.workerID, port: UInt16 = port, release: String = HostwrightIdentity.version,
                                   source: UUID = sourceNode) throws
            -> ClusterWorkerServiceStreamRequest {
            try .init(
                sourceNodeUUID: source,
                target: .init(targetNodeUUID: node, operationUUID: operation, binding: binding,
                    targets: [try .init(projectUUID: binding.projectUUID, nodeUUID: node, placementID: placement,
                                        placementEpoch: 1, assignmentGeneration: binding.generation)], controlRelease: release),
                serviceName: "echo", port: port
            )
        }
        let server = Task.detached {
            try await tcp.serve(banner: banner, expected: upload)
            try await tcp.serve(banner: banner, expected: Data())
        }
        defer { server.cancel() }

        try await worker.withSession(workerStore: store, serviceStream: { request, handoff, requireLive in
            try requireLive()
            XCTAssertEqual(handoff.nodeID, ClusterNodeID(uuid: worker.authority.controlNodeUUID))
            XCTAssertEqual(handoff.nodeID, ClusterNodeID(uuid: request.sourceNodeUUID))
            XCTAssertEqual(request.target.binding, binding)
            XCTAssertEqual(request.target.operationUUID, operation)
            guard request.port == port else { throw ClusterEnrolledLinkError.unauthorizedPeer }
            if request.target.targets.map(\.placementID) == [placement] {
                refusedPlacements.withLock { $0.append(placement) }
                throw ClusterEnrolledLinkError.unauthorizedPeer
            }
            XCTAssertEqual(request.target.targets.map(\.placementID), [siblingID])
            calls.withLock { $0 += 1 }
            let socket = try await DaemonClusterServiceSocket.connect(to: "127.0.0.1", port: port, deadline: .now + .seconds(3))
            return { stream in
                try await socket.forward(stream: stream) {
                    try requireLive()
                    guard !linkWasFenced.withLock({ $0 }) else { throw ClusterEnrolledLinkError.unauthorizedPeer }
                }
            }
        }) { session, timeout in
            let roster = ClusterNodeRepository(store: control)
            let report = try await session.readCompatibleCapacity(timeout: timeout)
            let authority = worker.authority
            try roster.recordWorkerReport(report, authenticatedWorker: .init(clusterUUID: authority.clusterUUID,
                nodeUUID: worker.workerID, certificateGeneration: authority.authorityGeneration,
                authoritySHA256: session.worker.authorityCertificateSHA256,
                presentedLeaf: .server(session.worker.certificateSHA256)), authority: authority)
            let node = try XCTUnwrap(roster.load(nameOrUUID: worker.workerID.uuidString))
            let pin = ClusterNodeRepository.PlacementPin(name: node.name, metadataDigest: try XCTUnwrap(node.placementMetadataDigest()), report: report)
            let journal = ClusterInitialUpJournal(store: control)
            _ = try journal.begin(operation: operation, project: project, planSHA256: digest, inputs: inputs,
                options: .init(authority: authority, subject: "service-stream", timeoutSeconds: 5, parallelism: 1),
                assignments: [worker.workerID: binding], placementPins: [worker.workerID: pin], authority: authority)
            try links.register(.init(target: .init(nodeUUID: worker.workerID, address: "127.0.0.1:4431",
                serverSHA256: session.worker.certificateSHA256), authority: authority, session: session),
                repository: ClusterWorkerRemovalRepository(store: control))
            do {
                _ = try await client.open(makeRequest(), timeout: timeout, authorize: {})
                XCTFail("A pending worker assignment cannot open a service stream.")
            } catch let error as ClusterEnrolledLinkError {
                XCTAssertEqual(error, .unauthorizedPeer)
            }
            XCTAssertEqual(calls.withLock { $0 }, 0)
            try journal.record(operation: operation, project: project, node: worker.workerID,
                               outcome: .init(status: .executed), authority: authority)
            do {
                _ = try await client.open(makeRequest(source: UUID()), timeout: timeout, authorize: {})
                XCTFail("The source must be the enrolled controller.")
            } catch let error as ClusterEnrolledLinkError {
                XCTAssertEqual(error, .unauthorizedPeer)
            }
            do {
                let invalid = try await session.openServiceStream(makeRequest(node: UUID()), timeout: timeout, authorize: {})
                invalid.cancel()
                XCTFail("Service streams require the authenticated destination worker.")
            } catch let error as ClusterEnrolledLinkError {
                XCTAssertEqual(error, .unauthorizedPeer)
            }
            let oldRelease = HostwrightIdentity.version == "0.0.1" ? "0.0.2" : "0.0.1"
            XCTAssertThrowsError(try makeRequest(release: oldRelease))
            do {
                let refused = try await session.openServiceStream(makeRequest(port: port == 1 ? 2 : 1), timeout: timeout, authorize: {})
                refused.cancel()
                XCTFail("The receiving worker refused the undeclared port.")
            } catch {}
            XCTAssertEqual(calls.withLock { $0 }, 0)

            try await withQUICTimeout(timeout) {
                let accepted = try await route.open(serviceName: "echo", port: port, client: client, timeout: timeout, authorize: {})
                defer { accepted.cancel() }
                let greeting = try await accepted.receive(minimumBytes: banner.count, maximumBytes: banner.count)
                XCTAssertEqual(greeting, banner)
                let heartbeat = try await session.readCompatibleCapacity(timeout: timeout)
                XCTAssertEqual(heartbeat.capacity.nodeID, worker.workerID)
                try await accepted.send(upload)
                try await accepted.finishSending()
                let echoed = try await accepted.receive(minimumBytes: upload.count, maximumBytes: upload.count)
                XCTAssertEqual(echoed, upload)
                let end = try await accepted.receive()
                XCTAssertNil(end)
            }

            try await withQUICTimeout(timeout) {
                let active = try await route.open(serviceName: "echo", port: port, client: client, timeout: timeout, authorize: {})
                defer { active.cancel() }
                let greeting = try await active.receive(minimumBytes: banner.count, maximumBytes: banner.count)
                XCTAssertEqual(greeting, banner)
                linkWasFenced.withLock { $0 = true }
                session.fence()
                _ = try? await active.send(upload)
                do {
                    let end = try await active.receive()
                    XCTAssertNil(end)
                } catch {}
            }
            XCTAssertEqual(calls.withLock { $0 }, 2)
            XCTAssertEqual(refusedPlacements.withLock { $0 }, [placement, placement])
        }
        try await server.value
    }

    func testServiceOpenRechecksAuthorityAfterAuditWrites() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-service-audit-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let control = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        let store = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        try control.migrate()
        try store.migrate()
        let worker = try MeasuredWorkerLink(controlStore: control)
        let digest = String(repeating: "a", count: 64)
        let project = UUID()
        let binding = try ClusterAssignmentBinding(assignmentUUID: UUID(), projectUUID: project, generation: 1,
            fencingToken: UUID(), manifestSHA256: digest, placementMapSHA256: digest, nodePlanSHA256: digest)
        let target = try ClusterDependencyTarget(projectUUID: project, nodeUUID: worker.workerID, placementID: UUID(),
            placementEpoch: 1, assignmentGeneration: 1)
        let operation = UUID()
        let controlAudit = TamperEvidentAuditTrail(store: control, keyStore: InMemoryAuditSigningKeyStore())
        let workerAudit = TamperEvidentAuditTrail(store: store, keyStore: InMemoryAuditSigningKeyStore())

        for fenceWorker in [true, false] {
            let workerCurrent = Mutex(true)
            let callerCurrent = Mutex(true)
            let endpointOpens = Mutex(0)
            let workerHook = ClusterReadAuditHook(trail: workerAudit) { event in
                if fenceWorker, event.reasonCode == "cluster.link.service-open.accepted" {
                    workerCurrent.withLock { $0 = false }
                }
            }
            let controlHook = ClusterReadAuditHook(trail: controlAudit) { event in
                if !fenceWorker, event.reasonCode == "cluster.link.service-open.opened" {
                    callerCurrent.withLock { $0 = false }
                }
            }
            try await worker.withTransport(workerStore: store, serviceStream: { _, _, _ in
                endpointOpens.withLock { $0 += 1 }
                return { stream in
                    let first = try await stream.receive()
                    XCTAssertNil(first)
                }
            }, workerExecutionAudit: workerHook, workerCredentialIsCurrent: { workerCurrent.withLock { $0 } }) {
                session, timeout, _, _ in
                let request = try ClusterWorkerServiceStreamRequest(sourceNodeUUID: worker.authority.controlNodeUUID,
                    target: .init(targetNodeUUID: worker.workerID, operationUUID: operation, binding: binding, targets: [target]),
                    serviceName: "echo", port: 8080)
                do {
                    let stream = try await session.openServiceStream(request, timeout: timeout, recorder: controlHook) {
                        guard callerCurrent.withLock({ $0 }) else { throw ClusterEnrolledLinkError.unauthorizedPeer }
                    }
                    stream.cancel()
                    XCTFail("A service open escaped the audit-time authorization fence.")
                } catch {
                    if fenceWorker {
                        XCTAssertFalse(workerCurrent.withLock { $0 })
                    } else {
                        XCTAssertEqual(error as? ClusterEnrolledLinkError, .unauthorizedPeer)
                        XCTAssertFalse(callerCurrent.withLock { $0 })
                    }
                }
                XCTAssertEqual(endpointOpens.withLock { $0 }, fenceWorker ? 0 : 1)
            }
        }
    }

    func testServiceOpenRequiresBoundedCanonicalEncoding() throws {
        let digest = String(repeating: "a", count: 64)
        let node = UUID()
        let project = UUID()
        let binding = try ClusterAssignmentBinding(assignmentUUID: UUID(), projectUUID: project, generation: 2, fencingToken: UUID(),
            manifestSHA256: digest, placementMapSHA256: digest, nodePlanSHA256: digest)
        let target = ClusterWorkerReadinessCollection(targetNodeUUID: node, operationUUID: UUID(), binding: binding,
            targets: [try .init(projectUUID: project, nodeUUID: node, placementID: UUID(), placementEpoch: 1, assignmentGeneration: 2)])
        let source = UUID()
        let request = try ClusterWorkerServiceStreamRequest(sourceNodeUUID: source, target: target, serviceName: "web", port: 8080)
        let bytes = try ControlPlaneCanonicalJSON.encode(request)
        XCTAssertEqual(try ClusterWorkerServiceStreamWire.decodeRequest(bytes).target.binding, target.binding)
        XCTAssertEqual(try ClusterWorkerServiceStreamWire.decodeRequest(bytes).sourceNodeUUID, source)
        XCTAssertThrowsError(try ClusterWorkerServiceStreamWire.decodeRequest(bytes + Data([10])))
        XCTAssertThrowsError(try ClusterWorkerServiceStreamWire.decodeRequest(Data(repeating: 32, count: 4097)))
        XCTAssertThrowsError(try ClusterWorkerServiceStreamRequest(sourceNodeUUID: source, target: target, serviceName: "web", port: 0))
        XCTAssertThrowsError(try ClusterWorkerServiceStreamRequest(sourceNodeUUID: node, target: target, serviceName: "web", port: 8080))
        let reply = ClusterWorkerServiceStreamWire.Reply(request: request, bytes: bytes)
        let replyBytes = try ControlPlaneCanonicalJSON.encode(reply)
        XCTAssertEqual(try ClusterWorkerServiceStreamWire.decodeReply(replyBytes), reply)
        XCTAssertEqual(reply.clusterOperationUUID, target.operationUUID)
        var changed = try XCTUnwrap(JSONSerialization.jsonObject(with: replyBytes) as? [String: String])
        changed["clusterOperationUUID"] = UUID().uuidString
        XCTAssertNotEqual(try ClusterWorkerServiceStreamWire.decodeReply(ControlPlaneCanonicalJSON.encode(changed)), reply)
        XCTAssertThrowsError(try ClusterWorkerServiceStreamWire.decodeReply(Data(repeating: 32, count: 513)))
    }

    func testOnlyAnExactOwnedNetworkSuppliesServiceAddresses() async throws {
        let project = UUID().uuidString.lowercased(), fence = UUID().uuidString.lowercased()
        let networkIdentity = try RuntimeNetworkIdentity(logicalName: "fixture", projectUUID: project)
        let network = networkIdentity.resourceUUID
        let runtimeName = networkIdentity.runtimeIdentifier
        let resource = UUID().uuidString.lowercased(), ownerFence = UUID().uuidString.lowercased()
        let provider = RuntimeProviderID.appleContainerCLI
        let labels = [RuntimeInventoryLabel(key: RuntimeManagedResourceIdentity.managedLabel, value: "true")]
        let owner = OwnershipRecord(
            id: UUID().uuidString.lowercased(), resourceIdentifier: "fixture-container", resourceType: "container", projectID: "project-demo",
            serviceName: "api", runtimeAdapter: provider.rawValue, createdAt: "2026-12-01T00:00:00Z", observedAt: "2026-12-01T00:00:00Z",
            cleanupEligible: true, metadataJSONRedacted: "{}", resourceUUID: resource, resourceGeneration: 4,
            projectResourceUUID: project, projectGeneration: 3, providerGeneration: 2, fencingToken: ownerFence
        )
        let container = RuntimeInventoryContainer(
            runtimeID: "fixture-container", name: "fixture-container", imageReference: "registry.example.test/api:fixture", lifecycle: .running,
            health: .init(availability: .available, state: .healthy), labels: labels,
            ownership: .init(resourceUUID: resource, projectUUID: project, resourceGeneration: 4, projectGeneration: 3,
                             providerID: provider, providerGeneration: 2, fencingToken: ownerFence),
            initConfiguration: .init(executable: "/bin/true", arguments: [], environment: [], workingDirectory: nil, user: nil), ports: [], mounts: [],
            networks: [.init(networkID: runtimeName, addresses: ["10.21.0.1/24", "10.21.0.2/24", "10.21.0.9/24", "10.21.9.9", "127.0.0.1"],
                             gateway: "10.21.0.1")], services: []
        )
        let record = NetworkStateResourceRecord(
            id: network, projectUUID: project, name: "fixture", runtimeName: runtimeName, generation: 5, providerID: provider.rawValue,
            providerGeneration: 2, fencingToken: fence, driver: .nat, requestedIPv4: .cidr("10.21.0.0/24"), requestedIPv6: .disabled,
            observedIPv4: ["10.21.0.2"], observedIPv6: [], desiredSHA256: String(repeating: "a", count: 64),
            observedSHA256: String(repeating: "b", count: 64),
            lifecycleState: .available, finalizerState: .active, operationGroupID: UUID().uuidString.lowercased(),
            createdAt: "2026-12-01T00:00:00Z", updatedAt: "2026-12-01T00:00:00Z"
        )
        func snapshot(fencing: String) throws -> RuntimeInventory {
            try RuntimeInventoryBuilder.build(
                machine: .init(state: .running, operatingSystem: "macOS", architecture: "arm64", runtimeVersion: "1.0.0", services: []),
                containers: [container], images: [], networks: [.init(
                    runtimeID: runtimeName, name: runtimeName, kind: "nat", addresses: ["10.21.0.0/24", "10.21.0.2"], labels: labels,
                    ownership: .init(resourceUUID: network, projectUUID: project, resourceGeneration: 5, projectGeneration: 3,
                                     providerID: provider, providerGeneration: 2, fencingToken: fencing)
                )], volumes: []
            )
        }
        let exact = try snapshot(fencing: fence)
        let routes = DaemonClusterServiceAddresses.ownedRoutes(container: container, owner: owner, networks: [record], inventory: exact)
        XCTAssertEqual(routes.map(\.address), ["10.21.0.9"])
        XCTAssertTrue(DaemonClusterServiceAddresses.ownedRoutes(container: container, owner: owner, networks: [record, record], inventory: exact).isEmpty)
        let changed = try snapshot(fencing: UUID().uuidString.lowercased())
        XCTAssertTrue(DaemonClusterServiceAddresses.ownedRoutes(container: container, owner: owner, networks: [record], inventory: changed).isEmpty)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-service-network-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        try store.migrate()
        try store.desiredStates.registerProjectForAdmission(.init(id: "project-demo", name: "demo", manifestPath: nil,
            manifestHash: record.desiredSHA256, createdAt: record.createdAt, updatedAt: record.updatedAt, resourceUUID: project,
            manifestVersion: HostwrightContractVersions.manifest, mutationProvider: provider.rawValue, providerGeneration: 2))
        let group = OperationGroupRecord(id: record.operationGroupID, operationID: UUID().uuidString.lowercased(),
            groupKind: "network-operation", projectID: "project-demo", serviceName: nil, plannedActionType: "network",
            status: .active, groupIdempotencyKey: record.desiredSHA256, planHash: record.desiredSHA256, checkpoint: "intent-persisted",
            lockOwner: "network-fence-fixture", lockExpiresAt: ISO8601DateFormatter().string(from: Date().addingTimeInterval(60)),
            rollbackAvailable: false, manualRecoveryHintRedacted: "", createdAt: record.createdAt, updatedAt: record.updatedAt,
            metadataJSONRedacted: "{}", fencingToken: fence)
        _ = try store.operationGroups.acquire(group)
        try store.withValidatedConnection { connection in
            try connection.run("""
                INSERT INTO network_resources (id, project_uuid, name, runtime_name, generation, provider_id, provider_generation,
                    fencing_token, driver, requested_ipv4, requested_ipv6, observed_ipv4_json, observed_ipv6_json, desired_sha256,
                    observed_sha256, lifecycle_state, finalizer_state, operation_group_id, created_at, updated_at)
                VALUES (?, ?, ?, ?, 5, ?, 2, ?, 'nat', '10.21.0.0/24', 'disabled', '["10.21.0.2"]', '[]', ?, ?, 'available', 'active', ?, ?, ?)
                """, bindings: [.text(network), .text(project), .text(record.name), .text(record.runtimeName), .text(provider.rawValue),
                    .text(fence), .text(record.desiredSHA256), .text(try XCTUnwrap(record.observedSHA256)),
                    .text(group.id), .text(record.createdAt), .text(record.updatedAt)])
        }
        let route = try XCTUnwrap(routes.first)
        try route.requireCurrent(in: store)
        let listener = try LoopbackService()
        let connected = try await DaemonClusterServiceSocket.connect(to: "127.0.0.1", port: listener.port,
            deadline: .now + .seconds(1), authorize: { try route.requireCurrent(in: store) })
        defer { connected.cancel() }

        try store.withValidatedConnection {
            try $0.run("UPDATE network_resources SET lifecycle_state = 'deleting', finalizer_state = 'releasing' WHERE id = ?",
                bindings: [.text(network)])
        }
        XCTAssertThrowsError(try route.requireCurrent(in: store)) {
            XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
        }
        do {
            _ = try await DaemonClusterServiceSocket.connect(to: "127.0.0.1", port: listener.port,
                deadline: .now + .seconds(1), authorize: { try route.requireCurrent(in: store) })
            XCTFail("A withdrawn network must fail before dialing.")
        } catch ClusterAssignmentStateError.staleAssignment {}
    }
}

final class LoopbackService: Sendable {
    private let descriptor: Int32
    let port: UInt16

    init() throws {
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard socket >= 0 else { throw POSIXError(.EIO) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(socket, $0, length) == 0 && getsockname(socket, $0, &length) == 0
            }
        }
        guard bound, Darwin.listen(socket, 2) == 0, fcntl(socket, F_SETFL, O_NONBLOCK) == 0 else {
            Darwin.close(socket)
            throw POSIXError(.EIO)
        }
        descriptor = socket
        port = UInt16(bigEndian: address.sin_port)
    }

    deinit { Darwin.close(descriptor) }

    func serve(banner: Data, expected: Data, reply: Data? = nil) async throws {
        let peer = try await withQUICTimeout(.seconds(10)) {
            while true {
                try Task.checkCancellation()
                let accepted = Darwin.accept(self.descriptor, nil, nil)
                if accepted >= 0 { return accepted }
                guard errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR else { throw POSIXError(.EIO) }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        defer { Darwin.close(peer) }
        var noSignal: Int32 = 1
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        guard fcntl(peer, F_SETFL, 0) == 0,
              setsockopt(peer, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0,
              setsockopt(peer, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0 else {
            throw POSIXError(.EIO)
        }
        if !banner.isEmpty { try send(banner, to: peer) }
        var received = Data()
        var readBuffer = [UInt8](repeating: 0, count: 128)
        while true {
            let count = readBuffer.withUnsafeMutableBytes { Darwin.recv(peer, $0.baseAddress, $0.count, 0) }
            guard count >= 0 else { throw POSIXError(.EIO) }
            if count == 0 { break }
            received.append(contentsOf: readBuffer.prefix(count))
            if reply != nil && received.count == expected.count { break }
            guard received.count <= expected.count else { throw POSIXError(.EBADMSG) }
        }
        guard received == expected else { throw POSIXError(.EBADMSG) }
        if let reply { try send(reply, to: peer) }
        else if !expected.isEmpty { try send(received, to: peer) }
    }

    private func send(_ bytes: Data, to peer: Int32) throws {
        guard bytes.withUnsafeBytes({ Darwin.send(peer, $0.baseAddress, $0.count, 0) }) == bytes.count else {
            throw POSIXError(.EIO)
        }
    }
}
