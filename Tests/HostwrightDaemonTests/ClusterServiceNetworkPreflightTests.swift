import Foundation
import HostwrightCluster
import HostwrightControlPlane
import HostwrightCore
import HostwrightManifest
import HostwrightNetworking
import HostwrightReconciler
@testable import HostwrightState
import XCTest
@testable import HostwrightDaemon

final class ClusterServiceNetworkPreflightTests: XCTestCase {
    func testGatewayPortRangeOverlapsLocalHostAccess() throws {
        let worker = UUID()
        let control = UUID()
        let placement = ClusterPlacementMap(projectUUID: UUID(), replicas: [
            .init(serviceName: "api", replicaIndex: 0, nodeUUID: worker, epoch: 1),
            .init(serviceName: "relay", replicaIndex: 0, nodeUUID: control, epoch: 1),
        ])
        let api = HostwrightService(name: "api", image: "local/api:latest", publishedPorts: [
            HostwrightPublishedPort(target: HostwrightPortSpan(start: 8_000, end: 8_100), protocolName: .tcp),
        ])
        func validate(hostAccessPort: Int) throws {
            var relay = HostwrightService(name: "relay", image: "local/relay:latest")
            relay.hostAccess = [HostwrightHostAccessEndpoint(hostname: "relay.example.test", port: hostAccessPort)]
            let manifest = HostwrightManifest(version: 3, project: "gateway", services: [api, relay])
            let graph = try ClusterReplicaActionGraph(manifest: manifest, placements: placement, controlNodeUUID: control)
            try ClusterGatewayPlacementValidation.requireUniquePorts(manifest: manifest, graph: graph)
        }

        XCTAssertNoThrow(try validate(hostAccessPort: 8_101))
        XCTAssertThrowsError(try validate(hostAccessPort: 8_100)) { error in
            guard case let .conflictingPort(node, port, service, binding) = error as? ClusterGatewayPlacementValidation.Refusal else {
                return XCTFail("Expected a TCP gateway port collision, got \(error)")
            }
            XCTAssertEqual(node, control)
            XCTAssertEqual(port, 8_100)
            XCTAssertEqual(service, "api")
            XCTAssertTrue(binding.contains("relay.example.test"))
        }
    }

    func testIngressTargetsBelowGatewayListenerRangeCanShareAPort() throws {
        let manifest = try ManifestValidator.validated("""
        version: 3
        project: gateway
        networks:
          backend: {}
        ingress:
          public:
            port: 8080
            routes:
              - {hostname: api.example.test, pathPrefix: /, methods: [GET], targetService: api, targetPort: 80}
              - {hostname: web.example.test, pathPrefix: /, methods: [GET], targetService: web, targetPort: 80}
        services:
          api:
            image: local/api:latest
            resources:
              requests: {cpus: 1, memory: 256MiB}
              limits: {cpus: 1, memory: 256MiB}
            networks: [backend]
            ports: [{target: 80, protocol: tcp}]
          web:
            image: local/web:latest
            resources:
              requests: {cpus: 1, memory: 256MiB}
              limits: {cpus: 1, memory: 256MiB}
            networks: [backend]
            ports: [{target: 80, protocol: tcp}]
          observer:
            image: local/observer:latest
            resources:
              requests: {cpus: 1, memory: 256MiB}
              limits: {cpus: 1, memory: 256MiB}
        """)
        let control = UUID()
        let placement = ClusterPlacementMap(projectUUID: UUID(), replicas: [
            .init(serviceName: "api", replicaIndex: 0, nodeUUID: UUID(), epoch: 1),
            .init(serviceName: "web", replicaIndex: 0, nodeUUID: UUID(), epoch: 1),
            .init(serviceName: "observer", replicaIndex: 0, nodeUUID: control, epoch: 1),
        ])
        let graph = try ClusterReplicaActionGraph(manifest: manifest, placements: placement, controlNodeUUID: control)
        XCTAssertNoThrow(try ClusterGatewayPlacementValidation.requireUniquePorts(manifest: manifest, graph: graph))
        let endpoints = ClusterGatewayPlacementValidation.endpointServices(manifest: manifest, graph: graph)
        XCTAssertEqual(endpoints.map(\.name), ["api", "web"])
        XCTAssertTrue(endpoints.allSatisfy { $0.ports == [.init(80...80)] })
    }

    func testControllerSendsActualEndpointsAndWorkerRechecksPlacement() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-cluster-endpoints-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let controlStore = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        let firstStore = SQLiteStateStore(path: root.appendingPathComponent("first.sqlite").path)
        let secondStore = SQLiteStateStore(path: root.appendingPathComponent("second.sqlite").path)
        try controlStore.migrate()
        try firstStore.migrate()
        try secondStore.migrate()

        let workers = try MeasuredWorkerLink.makeWorkers(controlStore: controlStore, count: 2)
        let first = workers[0]
        let second = workers[1]
        let authority = first.authority
        let project = UUID()
        let operation = UUID()
        let api = ClusterReplicaPlacement(serviceName: "api", replicaIndex: 0, nodeUUID: first.workerID, epoch: 4)
        let queue = ClusterReplicaPlacement(serviceName: "queue", replicaIndex: 0, nodeUUID: second.workerID, epoch: 7)
        let placement = ClusterPlacementMap(projectUUID: project, replicas: [queue, api])
        let manifest = try ManifestValidator.validated("""
            version: 3
            project: gateway
            services:
              api:
                image: local/api:latest
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
                ports: [{target: 8080, protocol: tcp}]
              queue:
                image: local/queue:latest
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
                ports: [{target: 9090, protocol: tcp}]
            """)
        let inputs = try ClusterAssignmentRecoveryInputs(
            canonicalManifest: ManifestCanonicalEncoder.encode(manifest),
            canonicalPlacementMapJSON: String(decoding: ControlPlaneCanonicalJSON.encode(placement), as: UTF8.self)
        )
        let offers = try Dictionary(uniqueKeysWithValues: workers.map { worker in
            (worker.workerID, try ClusterAssignmentOffer(
                assignmentUUID: UUID(), projectUUID: project, generation: 1, fencingToken: UUID(), inputs: inputs
            ))
        })
        for (worker, store) in [(first, firstStore), (second, secondStore)] {
            try store.withValidatedConnection {
                try $0.run("""
                    INSERT INTO cluster_membership (singleton, cluster_uuid, node_uuid, control_node_uuid, ca_certificate_sha256,
                        certificate_generation, membership_epoch) VALUES (1, ?, ?, ?, ?, ?, ?)
                    """, bindings: [
                        .text(authority.clusterUUID.uuidString.lowercased()), .text(worker.workerID.uuidString.lowercased()),
                        .text(authority.controlNodeUUID.uuidString.lowercased()), .text(authority.authoritySHA256),
                        .int64(authority.authorityGeneration), .int64(authority.membershipEpoch)
                    ])
            }
        }
        let expected: [ClusterServiceEndpointSlice.Service] = [
            .init(name: "api", ports: [.init(8080...8080)], replicas: [
                .init(nodeUUID: first.workerID, placementID: api.placementID(projectUUID: project), epoch: 4),
            ]),
            .init(name: "queue", ports: [.init(9090...9090)], replicas: [
                .init(nodeUUID: second.workerID, placementID: queue.placementID(projectUUID: project), epoch: 7),
            ]),
        ]
        let digest = String(repeating: "c", count: 64)
        @Sendable func verify(_ request: ClusterWorkerPlanSliceRequest, worker: MeasuredWorkerLink, store: SQLiteStateStore) throws -> String {
            let slice = try XCTUnwrap(request.endpointSlice)
            let offer = try XCTUnwrap(request.offer)
            XCTAssertEqual(slice, .init(projectUUID: project, nodeUUID: worker.workerID, services: expected))
            let workerAuthority = try ClusterWorkerAssignmentAuthority(
                clusterUUID: authority.clusterUUID, nodeUUID: worker.workerID, controlNodeUUID: authority.controlNodeUUID,
                caSHA256: authority.authoritySHA256, certificateGeneration: authority.authorityGeneration,
                membershipEpoch: authority.membershipEpoch, controlRelease: HostwrightIdentity.version,
                expiresAt: Date().addingTimeInterval(90)
            )
            let journal = ClusterWorkerAssignmentJournal(store: store)
            try journal.preview(offer, operationUUID: operation, authority: workerAuthority) { input in
                let verified = try ClusterWorkerPlacementPlanner.placement(
                    for: input, assignmentGenerations: request.assignmentGenerations, mode: .up, endpointSlice: slice
                )
                let legacy = try ClusterWorkerPlacementPlanner.placement(
                    for: input, assignmentGenerations: request.assignmentGenerations, mode: .up
                )
                XCTAssertEqual(verified.scope, legacy.scope)
                let changed = ClusterServiceEndpointSlice.Service(
                    name: "api", ports: [.init(8081...8081)], replicas: expected[0].replicas
                )
                let mismatched = ClusterServiceEndpointSlice(
                    projectUUID: project, nodeUUID: worker.workerID, services: [changed, expected[1]]
                )
                XCTAssertThrowsError(try ClusterWorkerPlacementPlanner.placement(
                    for: input, assignmentGenerations: request.assignmentGenerations, mode: .up, endpointSlice: mismatched
                )) { XCTAssertEqual($0 as? ClusterPlanCommitmentError, .confirmationMismatch) }
            }
            XCTAssertNil(try journal.current(project: project))
            return digest
        }

        let repository = ClusterWorkerRemovalRepository(store: controlStore)
        let links = DaemonClusterControlLinks()
        func register(_ session: ClusterEnrolledHeartbeat.ControlSession, node: UUID) throws {
            try links.register(.init(
                target: .init(nodeUUID: node, address: "127.0.0.1:4431", serverSHA256: session.worker.certificateSHA256),
                authority: authority, session: session
            ), repository: repository)
        }
        try await first.withSession(workerStore: firstStore, planSlice: { request, _ in
            try verify(request, worker: first, store: firstStore)
        }) { firstSession, _ in
            try register(firstSession, node: first.workerID)
            try await second.withSession(workerStore: secondStore, planSlice: { request, _ in
                try verify(request, worker: second, store: secondStore)
            }) { secondSession, _ in
                try register(secondSession, node: second.workerID)
                let dispatch = DaemonClusterWorkerLifecycleDispatch(repository: repository, links: links)
                let planned = try await dispatch.preview(
                    offers: offers, operationUUID: operation, command: .up, timeoutSeconds: 30, parallelism: 1
                )
                XCTAssertEqual(Set(planned.commitment.nodePlans.map(\.nodeUUID)), [first.workerID, second.workerID])
            }
        }
    }

    func testPreviewRejectsInvalidGatewayPlansBeforeDialing() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-cluster-gateway-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SQLiteStateStore(path: root.appendingPathComponent("state.sqlite").path)
        try store.migrate()
        let workers = try MeasuredWorkerLink.makeWorkers(controlStore: store, count: 3)
        let project = UUID()
        let placement = ClusterPlacementMap(projectUUID: project, replicas: [
            .init(serviceName: "api", replicaIndex: 0, nodeUUID: workers[0].workerID, epoch: 1),
            .init(serviceName: "backend", replicaIndex: 0, nodeUUID: workers[1].workerID, epoch: 1),
            .init(serviceName: "observer", replicaIndex: 0, nodeUUID: workers[2].workerID, epoch: 1),
        ])
        let dispatch = DaemonClusterWorkerLifecycleDispatch(
            repository: ClusterWorkerRemovalRepository(store: store), links: DaemonClusterControlLinks()
        )
        func preview(backendPorts: [String], apiProtocol: String = "tcp") async throws {
            let backendMappings = backendPorts.map { "{target: \($0), protocol: tcp}" }.joined(separator: ", ")
            let manifest = try ManifestValidator.validated("""
                version: 3
                project: gateway
                services:
                  api:
                    image: local/api:latest
                    resources:
                      requests: {cpus: 1, memory: 256MiB}
                      limits: {cpus: 1, memory: 256MiB}
                    ports: [{target: 8080, protocol: \(apiProtocol)}]
                  backend:
                    image: local/backend:latest
                    resources:
                      requests: {cpus: 1, memory: 256MiB}
                      limits: {cpus: 1, memory: 256MiB}
                    ports: [\(backendMappings)]
                  observer:
                    image: local/observer:latest
                    resources:
                      requests: {cpus: 1, memory: 256MiB}
                      limits: {cpus: 1, memory: 256MiB}
                """)
            let inputs = try ClusterAssignmentRecoveryInputs(
                canonicalManifest: ManifestCanonicalEncoder.encode(manifest),
                canonicalPlacementMapJSON: String(decoding: ControlPlaneCanonicalJSON.encode(placement), as: UTF8.self)
            )
            let offers = try Dictionary(uniqueKeysWithValues: workers.map { worker in
                (worker.workerID, try ClusterAssignmentOffer(
                    assignmentUUID: UUID(), projectUUID: project, generation: 1, fencingToken: UUID(), inputs: inputs
                ))
            })
            _ = try await dispatch.preview(offers: offers, operationUUID: UUID(), command: .up, timeoutSeconds: 30, parallelism: 1)
        }
        for (port, proto, explanation) in [
            ("8080", "tcp", "Gateway TCP port 8080 on node \(workers[2].workerID.uuidString.lowercased()) is shared by 'api' and 'backend'."),
            ("8081", "udp", "Service 'api' publishes UDP in a cross-node project."),
            ("80", "tcp", "Service 'backend' publishes TCP port 80 without an ingress route. Cross-node gateway ports start at 1024."),
            ("1023-1024", "tcp", "Service 'backend' publishes TCP port 1023 without an ingress route. Cross-node gateway ports start at 1024."),
        ] {
            do {
                try await preview(backendPorts: [port], apiProtocol: proto)
                XCTFail("The invalid gateway must be refused before worker planning.")
            } catch let refusal as HostwrightDiagnostic {
                XCTAssertEqual(refusal.code, .daemonConflict)
                XCTAssertEqual(refusal.message, explanation)
            }
        }
        do {
            let backendPorts = stride(from: 12_000, to: 16_096, by: 256).map { "\($0)-\($0 + 255)" }
            try await preview(backendPorts: backendPorts)
            XCTFail("A plan with more than 4096 gateway listeners must be refused before worker planning.")
        } catch let refusal as HostwrightDiagnostic {
            XCTAssertEqual(refusal.code, .daemonConflict)
            XCTAssertEqual(refusal.message,
                "Node \(workers[2].workerID.uuidString.lowercased()) exceeds the 4096 project listener limit.")
        }
        for ports in [["8081"], ["1024"]] {
            do {
                try await preview(backendPorts: ports)
                XCTFail("The valid gateway should proceed to the configured worker links.")
            } catch let unavailable as DaemonClusterWorkerLifecycleDispatch.DispatchError {
                let first = try XCTUnwrap(workers.map(\.workerID).min { $0.uuidString < $1.uuidString })
                XCTAssertEqual(unavailable, .workerUnavailable(first))
            }
        }
        XCTAssertNil(try ClusterInitialUpJournal(store: store).load(project: project))
    }

    func testGatewayLimitIncludesDistinctLocalHostAccessListeners() throws {
        let control = UUID()
        let worker = UUID()
        let placement = ClusterPlacementMap(projectUUID: UUID(), replicas: [
            .init(serviceName: "api", replicaIndex: 0, nodeUUID: worker, epoch: 1),
            .init(serviceName: "observer", replicaIndex: 0, nodeUUID: control, epoch: 1),
        ])
        let ranges = stride(from: 12_000, to: 16_096, by: 256).map {
            HostwrightPublishedPort(target: .init(start: $0, end: $0 + 255))
        }
        let api = HostwrightService(name: "api", image: "local/api:latest", publishedPorts:
            ranges + [.init(target: .init(start: 12_003, end: 12_007))])
        var observer = HostwrightService(name: "observer", image: "local/observer:latest")
        func validate(_ observer: HostwrightService) throws {
            let manifest = HostwrightManifest(version: 3, project: "gateway", services: [api, observer])
            let graph = try ClusterReplicaActionGraph(manifest: manifest, placements: placement, controlNodeUUID: control)
            try ClusterGatewayPlacementValidation.requireUniquePorts(manifest: manifest, graph: graph)
        }
        XCTAssertNoThrow(try validate(observer))
        observer.hostAccess = [.init(hostname: "observer.example.test", protocolName: .udp, port: 8080)]
        XCTAssertThrowsError(try validate(observer)) { error in
            XCTAssertTrue(String(describing: error).contains("4096 project listener limit"), "\(error)")
        }
    }
}
