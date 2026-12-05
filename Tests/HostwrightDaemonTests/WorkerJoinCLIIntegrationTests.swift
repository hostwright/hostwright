import Darwin
import Foundation
import Security
import XCTest
@testable import HostwrightCLI
@testable import HostwrightCluster
@testable import HostwrightDaemon
import HostwrightCommandTransport
import HostwrightControlPlane
import HostwrightState

final class WorkerJoinCLIIntegrationTests: XCTestCase {
    func testJoinWithoutAuthenticatedWorkerLeavesInputUnread() {
        var environment = CLIEnvironment.live
        environment.readSecretInput = {
            XCTFail("A refused join must leave the invitation unread.")
            throw CancellationError()
        }
        let local = HostwrightCLI.run(arguments: ["node", "join"], environment: environment)
        XCTAssertNotEqual(local.exitCode, 0)
        XCTAssertTrue(local.standardError.contains("authenticated local API"))

        let rejoin = HostwrightCLI.run(arguments: ["node", "join", "--rejoin"], environment: environment)
        XCTAssertNotEqual(rejoin.exitCode, 0)
        XCTAssertTrue(rejoin.standardError.contains("authenticated local API"))
    }

    func testRejoinRequestsAreExplicitAndUseOnlyProtectedInput() throws {
        var environment = CLIEnvironment.live
        let cluster = UUID()
        let worker = UUID()
        let data = Data([1, 2, 3])
        environment.readSecretInput = { data }
        environment.joinClusterWorker = { received, rejoin in
            XCTAssertEqual(received, data)
            XCTAssertTrue(rejoin)
            return ClusterWorkerJoinResult(clusterUUID: cluster, nodeUUID: worker, nodeName: "fixture", membershipEpoch: 3)
        }
        let joined = HostwrightCLI.run(arguments: ["node", "join", "--rejoin", "--json"], environment: environment)
        XCTAssertEqual(joined.exitCode, 0, joined.standardError)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(joined.standardOutput.utf8)) as? [String: Any])
        XCTAssertEqual(payload["nodeUUID"] as? String, worker.uuidString.lowercased())
        XCTAssertEqual(payload["rejoined"] as? Bool, true)

        environment.authorizedRejoinWorkerUUID = worker
        environment.issueClusterInvitation = { name, address, rejoin, authorizedWorker in
            XCTAssertEqual(name, "fixture")
            XCTAssertNil(address)
            XCTAssertTrue(rejoin)
            XCTAssertEqual(authorizedWorker, worker)
        }
        let issued = HostwrightCLI.run(arguments: ["node", "add", "Fixture", "--rejoin"], environment: environment)
        XCTAssertEqual(issued.exitCode, 0, issued.standardError)
        XCTAssertTrue(issued.standardOutput.contains("15 minutes"))
    }

    func testRejoinAuthorizationUsesExactDaemonWorkerScope() throws {
        let workerID = UUID().uuidString.lowercased()
        let name = UUID().uuidString.lowercased()
        var environment = CLIEnvironment.live
        environment.rejoinWorkerUUID = { requestedName in
            XCTAssertEqual(requestedName, name)
            return UUID(uuidString: workerID)
        }
        let route = try CLIControlRoute.classify(arguments: ["node", "add", name, "--rejoin"])
        func request(for route: CLIControlRoute) throws -> ControlRequestEnvelope {
            ControlRequestEnvelope(
                protocolRevision: .current, requestID: UUID().uuidString,
                operation: route.operation, timeoutMilliseconds: 5_000, body: try route.requestBody()
            )
        }
        let prepared = try CLIControlCommandExecutor.prepare(request: request(for: route), environment: environment)
        XCTAssertEqual(prepared?.route.authorizationScope.resourceIdentifier, workerID)
        let wrongWorker = route.withAuthorizationScope(
            CLIControlAuthorizationScope(projectIdentifier: nil, resourceIdentifier: name)
        )
        XCTAssertThrowsError(try CLIControlCommandExecutor.prepare(request: request(for: wrongWorker), environment: environment))
    }

    func testExpiredRejoinWaitsForServingPortToDrain() async throws {
        let handoff = DaemonClusterEnrollment.ListenerHandoff()
        let ready = AsyncStream.makeStream(of: Void.self)
        let cancelled = AsyncStream.makeStream(of: Void.self)
        let drained = AsyncStream.makeStream(of: Void.self)
        defer { drained.continuation.finish() }

        let serving = Task {
            await handoff.withServing { reservation in
                await reservation.cancelWhenRejoinStarts {
                    cancelled.continuation.yield()
                    cancelled.continuation.finish()
                }
                ready.continuation.finish()
                for await _ in drained.stream {}
            }
        }
        for await _ in ready.stream {}
        let rejoin = Task {
            try await handoff.withRejoinPort(until: ContinuousClock.now + .seconds(3)) { true }
        }
        try await withQUICTimeout(.seconds(2)) {
            var events = cancelled.stream.makeAsyncIterator()
            guard await events.next() != nil else { throw ClusterQUICLinkError.closed }
        }
        let acquiredBeforeDrain = await handoff.withPort { true }
        XCTAssertNil(acquiredBeforeDrain)
        drained.continuation.finish()
        await serving.value
        let acquiredAfterDrain = try await rejoin.value
        XCTAssertEqual(acquiredAfterDrain, true)
    }

    @MainActor
    func testProtectedTerminalJoinInstallsRealLoopbackEnrollment() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "hostwright-join-cli-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        let controlKeychain = try makeKeychain(at: directory.appendingPathComponent("control.keychain-db"))
        defer { SecKeychainDelete(controlKeychain) }
        let workerKeychain = try makeKeychain(at: directory.appendingPathComponent("worker.keychain-db"))
        defer { SecKeychainDelete(workerKeychain) }

        let controlStore = SQLiteStateStore(path: directory.appendingPathComponent("control.sqlite").path)
        let workerStore = SQLiteStateStore(path: directory.appendingPathComponent("worker.sqlite").path)
        try controlStore.migrate()
        try workerStore.migrate()
        _ = try ClusterControlBootstrap(store: controlStore, keychain: controlKeychain).initialize()
        let authority = ClusterEnrollmentAuthority(store: controlStore, keychain: controlKeychain)
        let policy = try loopbackPolicy()
        let token = try authority.issue(nodeName: "join-cli-worker", address: "127.0.0.1:\(policy.port)")
        let exported = try token.exportForOperator()

        var terminal: Int32 = -1
        var master: Int32 = -1
        guard openpty(&master, &terminal, nil, nil, nil) == 0 else { throw POSIXError(.EIO) }
        defer { close(master); close(terminal) }
        let input = try HostwrightSecretInputDescriptor(fileDescriptor: terminal)
        try input.prepare()
        defer { try? input.restore() }
        var settings = termios()
        XCTAssertEqual(tcgetattr(terminal, &settings), 0)
        XCTAssertEqual(settings.c_lflag & tcflag_t(ECHO | ECHONL), 0)
        let line = Data((exported + "\n").utf8)
        XCTAssertEqual(line.withUnsafeBytes { Darwin.write(master, $0.baseAddress, $0.count) }, line.count)
        let flags = fcntl(input.descriptor, F_GETFL)
        guard flags >= 0, fcntl(input.descriptor, F_SETFL, flags | O_NONBLOCK) == 0 else { throw POSIXError(.EIO) }

        let installation = ClusterWorkerEnrollmentInstallation(store: workerStore, keychain: workerKeychain)
        var environment = CLIEnvironment.live
        let descriptor = input.descriptor
        environment.readSecretInput = {
            try HostwrightSecretInputReader.readBytes(fileDescriptor: descriptor, stopAtNewline: true)
        }
        environment.joinClusterWorker = { bytes, rejoin in
            XCTAssertFalse(rejoin)
            let token = try ClusterEnrollmentToken(standardInput: bytes)
            let receipt = try await ClusterEnrollmentQUICExchange.join(using: token, policy: policy, installation: installation)
            return ClusterWorkerJoinResult(
                clusterUUID: token.invitation.clusterUUID, nodeUUID: token.invitation.workerNodeUUID,
                nodeName: token.invitation.nodeName, membershipEpoch: receipt.membershipEpoch
            )
        }
        let command = Task.detached { [environment] in
            HostwrightCLI.run(arguments: ["node", "join", "--json"], environment: environment)
        }
        do {
            try await withQUICTimeout(.seconds(7)) {
                while true {
                    do {
                        try await ClusterEnrollmentQUICExchange.dial(
                            invitation: token.invitation, authority: authority, handshakeTimeout: .milliseconds(350)
                        )
                        return
                    } catch {
                        try Task.checkCancellation()
                        try await Task.sleep(for: .milliseconds(40))
                    }
                }
            }
        } catch {
            command.cancel()
            _ = await command.value
            throw error
        }
        let result = await command.value
        try input.restore()
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertFalse(result.standardOutput.contains(exported))
        XCTAssertFalse(result.standardError.contains(exported))
        let output = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.standardOutput.utf8)) as? [String: Any])
        XCTAssertEqual(output["kind"] as? String, "node.join")
        XCTAssertEqual(output["nodeUUID"] as? String, token.invitation.workerNodeUUID.uuidString.lowercased())
        let credential = try ClusterWorkerMembershipRepository(store: workerStore).workerCredential()
        XCTAssertEqual(output["membershipEpoch"] as? Int64, credential.membershipEpoch)
        XCTAssertEqual(try installation.activeIdentity(role: .nodeAgentServer).credential.certificateSHA256, credential.serverSHA256)
    }

    private func makeKeychain(at url: URL) throws -> SecKeychain {
        let password = Data(UUID().uuidString.utf8)
        var keychain: SecKeychain?
        let status = url.path.withCString { path in
            password.withUnsafeBytes { bytes in
                SecKeychainCreate(path, UInt32(bytes.count), bytes.baseAddress, false, nil, &keychain)
            }
        }
        XCTAssertEqual(status, errSecSuccess)
        let created = try XCTUnwrap(keychain)
        XCTAssertEqual(password.withUnsafeBytes {
            SecKeychainUnlock(created, UInt32($0.count), $0.baseAddress, true)
        }, errSecSuccess)
        return created
    }

    private func loopbackPolicy() throws -> ClusterNodeListenerPolicy {
        let socket = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard socket >= 0 else { throw POSIXError(.EIO) }
        defer { close(socket) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        try withUnsafeMutablePointer(to: &address) { pointer in
            try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                guard Darwin.bind(socket, socketAddress, size) == 0,
                      Darwin.getsockname(socket, socketAddress, &size) == 0 else { throw POSIXError(.EIO) }
            }
        }
        return try ClusterNodeListenerPolicy(
            interface: "lo0", address: "127.0.0.1", port: UInt16(bigEndian: address.sin_port), allowedPeerCIDRs: ["127.0.0.1/32"]
        )
    }
}
