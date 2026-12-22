#if HOSTWRIGHT_TEST_RUNTIME
import CryptoKit
import Darwin
import Foundation
import HostwrightCluster
import HostwrightControlPlane
import HostwrightReconciler
import HostwrightState
import XCTest
@testable import HostwrightDaemon

extension TestRuntimeFlavorTests {
    func testRecordingGatewayRejectsUnscopedOrAmbiguousListeners() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent("stand-in-gateway.json")
        func write(_ entries: [RecordingGateway.Entry]) throws {
            try JSONEncoder().encode(entries).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
        let project = UUID()
        let held = try LoopbackService()
        let entry = RecordingGateway.Entry(projectUUID: project, service: "api", port: held.port)
        XCTAssertNil(try RecordingGateway.load(home: home, address: "127.0.0.1", inbound: .init()))
        try write([entry])
        for address in ["0.0.0.0", "::1", "224.0.0.1", "8.8.8.8", "127.0.0.1"] {
            XCTAssertThrowsError(try RecordingGateway.load(home: home, address: address, inbound: .init()))
        }
        XCTAssertTrue(RecordingGateway.privateAddress("192.168.64.15"))
        XCTAssertTrue(RecordingGateway.privateAddress("172.16.0.1"))
        XCTAssertFalse(RecordingGateway.privateAddress("172.32.0.1"))
        let pinned = RecordingGateway.Entry(projectUUID: project, service: "api", port: 8081, destinationNodeUUID: UUID())
        try write([pinned])
        XCTAssertEqual(try RecordingServiceMap.load(home: home, outbound: true).approved, [pinned])
        try FileManager.default.copyItem(at: file, to: home.appendingPathComponent(RecordingServiceMap.filename))
        let malformed = [["projectUUID": project.uuidString, "service": "api", "port": 8081,
                          "destinationNodeUUID": NSNull()]] as [[String: Any]]
        try JSONSerialization.data(withJSONObject: malformed).write(to: file)
        XCTAssertThrowsError(try RecordingServiceMap.load(home: home, outbound: true))
        XCTAssertThrowsError(try RecordingServiceMap.load(home: home))
        try write([.init(projectUUID: project, service: "api", port: 8081, localPort: 18081)])
        XCTAssertThrowsError(try RecordingServiceMap.load(home: home, outbound: true))
        try write([.init(projectUUID: project, service: "api", port: 8081),
                   .init(projectUUID: UUID(), service: "db", port: 8082)])
        XCTAssertThrowsError(try RecordingGateway.load(home: home, address: "127.0.0.1", inbound: .init()))
        let free = try LoopbackService().port
        try write([.init(projectUUID: project, service: "db", port: free)])
        let output = home.appendingPathComponent("stand-in-ready.hosts")
        try Data("preserve".utf8).write(to: output)
        XCTAssertThrowsError(try RecordingGateway.load(home: home, address: "127.0.0.1", inbound: .init()))
        XCTAssertEqual(try String(contentsOf: output, encoding: .utf8), "preserve")
        try FileManager.default.removeItem(at: output)
        try FileManager.default.createSymbolicLink(at: output, withDestinationURL: file)
        XCTAssertThrowsError(try RecordingGateway.load(home: home, address: "127.0.0.1", inbound: .init()))
        try write([entry])
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        XCTAssertThrowsError(try RecordingServiceMap.load(home: home, outbound: true))
        withExtendedLifetime(held) {}
    }

    func verifyRecordingRelay(
        _ outbound: RecordingGateway, store: SQLiteStateStore, enrolled: MeasuredWorkerLink,
        remote: ClusterReplicaPlacement, binding: ClusterAssignmentBinding, operation: UUID
    ) async throws {
        let gateway = DaemonClusterWorkerGateway(store: store)
        let entry = try XCTUnwrap(outbound.entries.first)
        let placement = try XCTUnwrap(UUID(uuidString: remote.placementID(projectUUID: binding.projectUUID)))
        let assignment = try XCTUnwrap(ClusterWorkerAssignmentJournal(store: store).current(project: binding.projectUUID))
        let split = ClusterPlacementMap(projectUUID: binding.projectUUID, replicas: [
            remote, .init(serviceName: remote.serviceName, replicaIndex: 1, nodeUUID: UUID(), epoch: 1),
        ])
        XCTAssertNil(entry.approvedDestination(for: assignment, in: split))
        try await enrolled.withTransport(workerStore: store, gatewayReadiness: { update, link, _, authorize in
            try gateway.updateReadiness(update, on: link, authorize: authorize)
        }, registerWorkerRelay: { link, _, authorize in
            gateway.register(link, authorize: authorize)
        }) { session, timeout, _, _ in
            session.receiveServiceRelays { stream in
                let (request, bytes, traced) = try await ClusterServiceRelayWire.receiveRequest(
                    on: stream, requiresTrace: session.requiresTracedOperations, authorize: session.requireUnfenced)
                XCTAssertEqual(request.operationUUID, operation)
                XCTAssertEqual(request.sourceAssignmentUUID, binding.assignmentUUID)
                XCTAssertEqual(request.destinationNodeUUID, remote.nodeUUID)
                XCTAssertEqual(request.placementID, placement)
                XCTAssertEqual(request.service, entry.service)
                XCTAssertEqual(request.port, entry.port)
                let reply = ClusterServiceRelayWire.Reply(requestUUID: request.requestUUID,
                    requestDigest: Data(SHA256.hash(data: bytes)), operationUUID: operation)
                try await stream.sendFrame(ControlPlaneCanonicalJSON.encode(reply), maximumPayloadBytes: ClusterServiceRelayWire.maximumReplyBytes)
                if traced { try await stream.traceServicePayload(operation: operation) }
                try await stream.send(Data("hello".utf8), priority: .bulk)
                let echo = try await stream.receive(minimumBytes: 5, maximumBytes: 5)
                XCTAssertEqual(echo, Data("hello".utf8))
                // The relay task cancels its stream on return. Consume the client's FIN
                // before replying so that cleanup cannot reset the last response.
                let end = try await stream.receive()
                XCTAssertNil(end)
                try await stream.send(Data("ok".utf8), priority: .bulk)
                try await stream.finishSending()
            }
            func update(_ sequence: UInt64, _ ready: Set<UUID>) -> ClusterGatewayReadinessUpdate {
                .init(targetNodeUUID: enrolled.workerID, operationUUID: operation, binding: binding,
                      sequence: sequence, validForMilliseconds: 10_000, placements: ready)
            }
            XCTAssertThrowsError(try gateway.recordingRoute(entry))
            try await session.publishGatewayReadiness(update(1, [placement]), timeout: timeout, authorize: {})
            let route = try gateway.recordingRoute(entry)
            if remote.nodeUUID != enrolled.authority.controlNodeUUID {
                var unpinned = entry
                unpinned.destinationNodeUUID = nil
                XCTAssertThrowsError(try gateway.recordingRoute(unpinned))
            }
            for wrong in [UUID(), enrolled.workerID] {
                var redirected = entry
                redirected.destinationNodeUUID = wrong
                XCTAssertThrowsError(try gateway.recordingRoute(redirected))
            }
            XCTAssertThrowsError(try gateway.recordingRoute(.init(projectUUID: UUID(), service: entry.service, port: entry.port)))
            XCTAssertThrowsError(try gateway.recordingRoute(.init(projectUUID: binding.projectUUID, service: entry.service,
                                                                 port: entry.port == 8081 ? 8082 : 8081)))
            func waitForRecord(_ expected: Bool) async throws {
                let line = "\(outbound.address) \(entry.service) \(entry.service).\(entry.projectUUID.uuidString.lowercased()).hostwright.internal\n"
                try await withQUICTimeout(.seconds(4)) {
                    while true {
                        if let text = try? String(contentsOf: outbound.hosts, encoding: .utf8),
                           text.contains(line) == expected { return }
                        try await Task.sleep(for: .milliseconds(25))
                    }
                }
            }
            let serving = Task { await outbound.run(gateway) }
            defer { serving.cancel() }
            try await waitForRecord(true)
            // The blocking TCP client waits for a relay running on the cooperative pool.
            // Keep its socket calls off that pool even on a single-thread executor.
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result { try Self.probeGateway(port: entry.port) })
                }
            }
            try await session.publishGatewayReadiness(update(2, []), timeout: timeout, authorize: {})
            XCTAssertThrowsError(try route.authorize())
            try await waitForRecord(false)
            serving.cancel()
            await serving.value
            let rebound = try RecordingGateway.Listener(address: outbound.address, port: entry.port)
            withExtendedLifetime(rebound) {}
            XCTAssertThrowsError(try gateway.recordingRoute(entry))
        }
    }

    private static func probeGateway(port: UInt16) throws {
        let client = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard client >= 0 else { throw POSIXError(.EIO) }
        defer { Darwin.close(client) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = port.bigEndian
        var timeout = timeval(tv_sec: 4, tv_usec: 0)
        var one: Int32 = 1
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(client, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard connected,
              setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, 4) == 0,
              setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0
        else { throw POSIXError(.ECONNREFUSED) }
        func expect(_ text: String) throws {
            let expected = Array(text.utf8)
            var received: [UInt8] = []
            while received.count < expected.count {
                var buffer = [UInt8](repeating: 0, count: expected.count - received.count)
                let count = buffer.withUnsafeMutableBytes { Darwin.recv(client, $0.baseAddress, $0.count, 0) }
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else {
                    throw POSIXError(count == 0 ? .ECONNRESET : POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                received.append(contentsOf: buffer.prefix(count))
            }
            guard received == expected else { throw POSIXError(.EBADMSG) }
        }
        try expect("hello")
        try Data("hello".utf8).withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                let count = Darwin.send(client, bytes.baseAddress?.advanced(by: sent), bytes.count - sent, 0)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                sent += count
            }
        }
        guard Darwin.shutdown(client, SHUT_WR) == 0 else { throw POSIXError(.EPIPE) }
        try expect("ok")
        var trailing: UInt8 = 0
        while true {
            let count = Darwin.recv(client, &trailing, 1, 0)
            if count < 0 && errno == EINTR { continue }
            guard count == 0 else { throw POSIXError(count < 0 ? POSIXErrorCode(rawValue: errno) ?? .EIO : .EBADMSG) }
            break
        }
    }
}
#endif
